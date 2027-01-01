# Smoke runbook — core user journeys

Run this after any change to prove core functionality is alive. It walks the
operator journeys end-to-end from a real client (the iOS simulator) against a
freshly-booted gateway; steps that are awkward to drive through the simulator
have a CLI fallback (marked ⌥). Every step names its PASS condition — an
observable frame, bubble, or row. The DB checks use
`sqlite3 <base_dir>/state.db`.

For a fresh installation, run [setup](../README.md#full-install). Setup
prints the installation plan. Check [gateway readiness](OPERATING.md#check-readiness)
before starting these journeys.

Conventions: GATEWAY = the gateway under test (fresh base_dir unless the run
says otherwise). First device to pair becomes the admin user. `tb` = the
reference CLI with TIGHTBEAM_URL/TIGHTBEAM_TOKEN pointed at GATEWAY (token
from `<base_dir>/gateway.json`).

## Bounded fresh-agent deploy readiness

The full feature smoke changes org rules, identity and config and creates its
own work. Do not run that suite as a production deploy-readiness check.
Use an already-installed gateway in an explicitly authorized disposable base,
with existing supported credentials and a permitted non-production test host:

```sh
TIGHTBEAM_BASE_DIR=/absolute/owned/test-base \
TIGHTBEAM_SMOKE_OWNED_BASE=/absolute/owned/test-base \
TIGHTBEAM_SMOKE_OWNER='<admin-user-id>' \
TIGHTBEAM_SMOKE_MODE=readiness \
mix run --no-start scripts/feature_smoke.exs
```

`TIGHTBEAM_SMOKE_OWNER` is required: an admin user id present in the copied
org's `state.db`. Without it the smoke stops before its first gateway request.
Supply per-harness model/effort settings as required by the feature smoke.
This route only spawns a new session, wakes it, reads its wake-bound delivered
assistant reply and checks retirement. It does not install rules, edit identity
or config, redeploy homes, or sweep unrelated work. The base acknowledgment
records scope; it is not permission to use production. Record the installed
package/source identity alongside the emitted lifecycle IDs and retirement
result. No real-harness proof is implied by unit tests. Harness parity below
still applies; narrowed runs are incomplete for skipped harnesses.

### 0.1.9 release acceptance: retired failed-turn session (GH #15)

In an authorized disposable org, create a throwaway agent using a model the
selected harness rejects, and record its session key, parent, turn count and
parent notifications. Wake it and confirm its turn failed;
without that pre-retirement failure, this check cannot pass. Retire that agent,
then observe beyond the failed-turn retry interval. PASS: the retired agent
gets no new turns or re-enqueued work, and its parent gets no new retry or
escalation notice from that agent. Record the exact installed 0.1.9 revision,
harness/version, retirement time, observation interval and before/after counts.
This is an acceptance check for the installer;
do not run it against the live org.

## Harness parity (normative for every run)

This runbook is a MATRIX, not a list: one full pass PER HARNESS the org
supports. Recorded live examples exist for claude on `claude-sonnet-5`, codex
on `gpt-5.6-sol`, and Pi on `opencode-go/gpt-5.6-luna`, each at effort
`medium`. Cursor is registered but has no recorded live model or live leg;
supply a model returned by that org's Cursor catalog rather than inventing a
default. Use a
session of that harness for every step. A smoke run's verdict is
INCOMPLETE — not passed — until every harness leg has run or been WAIVED by
name with the blocker stated (e.g. "codex leg waived: no codex grant in the
org's auth store"). A silent single-harness run is not a smoke run.

Steps behave identically across harnesses unless annotated:
- **[claude-only]** — the mechanism exists only on claude per
  `shared/specs/tightbeam/harness-support.md` (the canonical matrix). On
  codex the step becomes its NEGATIVE check where one is stated.
- **[codex-only]** — the mechanism exists only on codex; claude does not run
  that step.
- **[divergent]** — all harnesses run it, PASS conditions differ as noted.

Every `codex exec` invocation redirects `</dev/null`; an open stdin hangs it.

The matrix document is the authority on which rows diverge; a smoke step
verifying a matrix row cites it, and a matrix claim with no verifying smoke
step or test is marked unverified there. Discovering un-annotated divergence
during a run is itself a FINDING: record it, amend the matrix and this
runbook in the same change.

Per-harness annotations for the existing sections:
- §1 step 4 (tool use): [divergent] — codex tool titles/progress vocabulary
  differ; PASS is still "progress label during turn, output reported".
- §6 step 13 (model picker/footer): [divergent] — codex refs are
  `gpt-5.6-sol[low..xhigh]`, `gpt-5.6-luna[medium]`.
- §9 rails (17–24): [divergent]. Claude asserts hooks in `settings.json`;
  codex asserts `hooks.json` with the org entries plus the trailing
  `tightbeam-probe` entry, still NO `settings.json` in the codex home; Pi
  asserts `extensions/tightbeam.ts`, whose embedded hook map has the same
  entries and trailing probe.
  No projected home contains archetype guidance.
- Skills verification (when a step exercises one): [divergent] — claude
  invokes via its native Skill tool; codex must READ the skill file by the
  path the Operations pointer names. PASS for codex is the agent quoting
  skill content it read on demand, not a claim of native discovery. Pi uses
  native discovery under `.pi/skills`.

## Preflight: harnesses are installed and logged in

The smoke ASSUMES every harness it exercises is already installed and logged in
on every host a leg will place sessions on. Onboarding is a separate activity
with its own runbook: `docs/ONBOARDING.md`. Installing a satellite and its
harness CLIs is `docs/SATELLITE.md`.

Verify it cheaply, then get on with the run. Per `{host, harness}` in scope:

P2. **Credential live — AUTHORITATIVE.** Read it off the gateway's boot summary.
    `tightbeam list` shows a model list for every harness on every host: the
    host's own catalog where it has one, otherwise the known-model list, so a
    non-empty list does not prove a live credential.
P1. **Binary present — EXPLANATORY, never a verdict on its own.** Its job is to
    explain a P2 failure. The PATH depends on the role: a **satellite** is judged
    on the non-interactive ssh PATH (`ssh <host> <binary> --version`); the
    **gateway host** is judged on the gateway service's own `Environment=PATH`,
    which its adapters inherit. A gateway-host binary absent from the
    non-interactive ssh PATH is not a failure — failing a host on P1 alone
    waives healthy legs.

FAIL FAST on P2. Do not repair auth inside a smoke run, and do not infer
liveness from a login prompt or a file's presence:

- binary missing → `docs/SATELLITE.md`
- credential missing, dead, or kind unrecorded → `docs/ONBOARDING.md`

A `{host, harness}` that fails preflight is either fixed before the run or
carried as a NAMED WAIVER in the scorecard. After a clean preflight, any
downstream auth-shaped failure is a FINDING — something rotated or leaked
mid-run — never noise to shrug at.

## Fresh-org provisioning (what "auth seeded" actually means)

A fresh base_dir is NOT ready after copying files around; each item below is a
seam with its own shape, and every one of these was rediscovered the hard way
on 2026-07-25:

- **Credentials live only in exact harness homes** — one regular credential file
  plus the same home's metadata row. The metadata `kind` tells each credential
  seam which provider route to use. Copying another host's home is not onboarding. See
  `docs/ONBOARDING.md` for the layout and the only sanctioned path to create
  it (`tightbeam onboard <provider>`, run on that host).
- **Codex model catalog** needs nothing seeded. It is one HTTPS call the host
  makes with its own grant, filtered by the version of that host's `codex`
  binary — so a working credential and a current `codex` on PATH are the whole
  requirement. An outdated `codex` yields an EMPTY catalog with no error from
  the provider; the refusal names the version and says to upgrade the binary.
- **Pi model catalog** is a host-local call to Pi's public provider catalog.
  The credential gate still requires the host's banked OpenCode Go key before
  the inventory is routable; catalog membership alone is not model liveness.
- **Default model must match default harness** (`TIGHTBEAM_DEFAULT_HARNESS` /
  `TIGHTBEAM_DEFAULT_MODEL`, or archetype `[defaults]`); the claude default
  against a codex org fails `model_unavailable` at spawn.
- **The identity repo working tree must stay clean.** Anything hand-placed
  under `identity/` (e.g. a rules fixture) must be COMMITTED, or every
  identity verb wedges with "identity working tree is dirty".
- **"Copy the org" means two DIFFERENT things depending on which harness you
  are driving.** `ClientE2E.LegGateway.provision!/3` copies `adapters/`,
  authoritative `homes/` and `identity/`, and adds the candidate-built
  `bin/tightbeam`; it never copies legacy `auth/` and deliberately OMITS `state.db`, because a client-e2e leg
  must have no history and bootstraps its first user through the app's own J0
  pairing. `feature_smoke.exs` needs the opposite: a fully provisioned org
  whose `state.db` already holds the owner as an ADMIN, because it drives
  admin-only verbs (`identity-status`, `config`) as `--as-user` over HTTP with
  no pairing step. Provisioning a feature-smoke org with `provision!/3` boots
  fine and then fails several checks in with `admin required`, which looks
  nothing like its cause. For feature smoke, copy the whole template org
  including `state.db` (minus logs and `work/`) and let `TIGHTBEAM_PORT`
  rewrite `gateway.json` at boot.
- **`feature_smoke.exs` is a LOCAL-HOST HERMETIC driver, and only that.** It
  runs one leg per registry harness, every one of them on
  `Placement.local_host_name()` — there is no host dimension. It also spawns
  into the `reviewer-code` archetype and commits a rule fixture into the identity
  repo as a side effect, so it wants an org it may mutate. **The satellite
  host×harness matrix is agent-driven through the journeys below, and
  deliberately has no script**: real-host e2e is a runbook plus a flexible
  agent, and a host-blind script cannot reach a satellite at all.
- **`feature_smoke.exs` runs with `mix run --no-start`.** A plain `mix run`
  boots a second gateway that OVERWRITES `gateway.json` and silently redirects
  the smoke away from the gateway under test. The script enumerates
  `Tightbeam.Harness.all/0`, runs one complete leg per registry entry, and adds
  that leg's `harness`, `model`, and `effort` to every spawn explicitly. A model
  is named by FIELDS, never one packed string: supply the model per leg through
  `TIGHTBEAM_SMOKE_MODEL_<UPPERCASE_WIRE_NAME>`, its reasoning level through
  `TIGHTBEAM_SMOKE_EFFORT_<…>`, and a vendor context-window variant, if the leg
  needs one, through `TIGHTBEAM_SMOKE_CONTEXT_<…>`. Missing model configuration
  refuses the run before the first leg. Use the cheapest model that can run the
  inference in the tests. For the current registry:

  ```sh
  TIGHTBEAM_BASE_DIR=/absolute/owned/test-base \
  TIGHTBEAM_SMOKE_OWNED_BASE=/absolute/owned/test-base \
  TIGHTBEAM_SMOKE_OWNER='<admin-user-id>' \
  TIGHTBEAM_SMOKE_MODEL_CLAUDE='claude-haiku-4-5' TIGHTBEAM_SMOKE_EFFORT_CLAUDE='medium' \
  TIGHTBEAM_SMOKE_MODEL_CODEX='gpt-5.6-luna' TIGHTBEAM_SMOKE_EFFORT_CODEX='medium' \
  TIGHTBEAM_SMOKE_MODEL_CURSOR='<catalog-listed-cursor-model>' \
  TIGHTBEAM_SMOKE_MODEL_PI='opencode-go/gpt-5.6-luna' TIGHTBEAM_SMOKE_EFFORT_PI='medium' \
  mix run --no-start scripts/feature_smoke.exs
  ```

  `TIGHTBEAM_SMOKE_OWNER` is required: an admin user id present in the copied
  org's `state.db`. The smoke acts as that user and has no default; without it
  the run stops before its first gateway request.

  Claude model ids are passed exactly to the installed local client. The catalog is
  useful discovery data, not an admission list: the smoke succeeds only when that
  client accepts the requested id and its readback confirms the same model. A client
  rejection fails the model apply; Tightbeam never substitutes an alias or older model.

  Replace `<catalog-listed-cursor-model>` with a model returned by the target
  org's Cursor catalog. It is an input placeholder, not a default or a claim of
  live support. Until Cursor credential liveness and a model are available, set
  `TIGHTBEAM_SMOKE_LEGS=claude,codex` and record Cursor as
  `INCOMPLETE(parity)` with the credential/model blocker.

  Each registered harness must have its credential preflight and catalog
  bootstrap complete first. The gateway
  Success is reported separately as
  `feature-smoke leg <wire>: <n> checks PASS`; absence of any registered leg is
  not a pass.

## 0. Boot + pair

1. [auto: J0] Boot the gateway (fresh base_dir; auth seeded for the claude harness).
   PASS: `GET /version` returns `{"protocolVersion":1,...}`.
2. [auto: J0] In the client: set the server URL, pair with a claimed name
   (`POST /api/setup/device`, then `POST /api/setup/main-session`).
   PASS: pairing succeeds instantly (first user bootstrap); the Firehose
   change stream answers `auth_result` success and `subscription_ready` (app
   leaves the connecting state); the catalog (`GET /api/streams`) shows one
   "Main" stream.
   DB: one `allowlisted` device; one `users` row with `isAdmin=1`.

## 1. Converse (the fundamental loop)

3. [auto: J1] Post "hello, who are you?" in Main.
   PASS: echo bubble immediately; working indicator ON; assistant bubble
   arrives; indicator clears WITHOUT lingering. DB: turn row `delivered`.
   On the wire the client reads all of this from the Firehose change stream:
   the echo and the reply are `message.created`, and the indicator is the
   session's turn lifecycle (`turn.started` on, `turn.ended` off).
   The indicator's ON/OFF is the INVARIANT — its absence, or a lingering
   indicator, is a failure. Its LABEL is not: the substrate relays labels the
   harness reports (`tool_call*` → its title) and fabricates none, so a plain
   conversational turn can legitimately run with an unlabeled indicator. A
   label is REQUIRED only where an event backs it — step 4, which is also the
   proof CAP-012 cites. Measured on the claude leg at
   `claude-sonnet-5[medium]` (client-e2e run 0e40b93): a plain turn and an
   explicitly reasoning-provoking turn each produced the full sequence with
   no progress label, claude-agent-acp having sent no thought chunk. The user-visible consequence — an unlabeled
   indicator during ordinary conversation — is a CLIENT presentation concern
   (clawline `docs/notes/typing-label-local-fallback.md`), not a substrate
   defect and not a driver assertion.
4. [auto: J1] Post a message that provokes tool use ("run `uname -a` and tell me what
   it says").
   PASS: a tool call shows during the turn (`tool_call.started` on the change
   stream); assistant bubble reports the output; indicator clears.
4b. [auto: J1] Attach a PNG and a text file to one message and ask for the text
   file's contents. Then download both files from the conversation.
   PASS: the bubble shows both files; the reply holds the text file's
   contents, which only an agent that received the file can know; history marks
   both files `delivered`; each downloaded file has the bytes and type that were
   sent. DB: the message row's `attachments` holds both references; each file's
   latest `message_attachment_delivery_results` row is `delivered`.
4c. [auto: J1] Read step 4's tool turn events (`GET /api/sessions/:key/turn-events?turnSeq=`,
   each event's detail, and `tool_call.event_recorded` on the change stream).
   PASS on the codex and claude legs, whose pinned adapters are mapped
   (docs/tool-activity.md): every tool event carries a v1 `activity` block
   bound to Main, that turn and its own call; the ended block reports
   `completed`; on codex the execute call reports exit code 0, on claude
   `termination` is null. PASS on any other harness: its tool events carry no
   `activity` on the collection, detail or notice; a leg that recorded no tool
   event for the turn reports this step as manual (not applicable). On every
   leg the notice matches the stored event and assistant segments carry no
   `activity`; each tool call commits exactly one `tool.ended`, alone when
   the adapter's first notification is terminal or after one `tool.started`,
   and each tool event is announced exactly once during the turn. A plan that
   selects a call's outcome is re-read on that one end (docs/tool-activity.md).

## 2. Session lifecycle

5. [auto: J2] Create a second session (client stream UI; ⌥ `tb spawn --display
   "Smoke" --as-user <admin>`).
   PASS: `session.spawned` lands live — the new stream appears in the catalog
   WITHOUT reconnecting. Post in it; assistant replies. DB: sessions row,
   `origin` = the creator.
5b. [auto: J2] Pair a second person's device under another name, and approve it as
   the admin (⌥ `tb approve-device <deviceId> --as-user <admin>`). Each person
   sets their display name in Chat. The second person creates a session; the
   admin posts in it, then the second person does, asking for different replies.
   PASS: the device is refused with `pair_pending` until it is approved, then
   enrolls as a different, non-admin user. Both people see both posts and both
   replies live, and the same four messages, with the same text, in history. Each
   post shows its own sender's display name. DB: the second device is
   `allowlisted` for its own user; each message row's `sender` is its poster and
   its `submitter` holds their display name.
6. [auto: J2] Rename it (client stream UI; ⌥ `tb`/PATCH via session sheet).
   PASS: `session.updated` — name changes in the catalog live.
7. [auto: J2] Delete it (client stream UI; ⌥ `tb retire <key> --as-user <admin>`).
   PASS: `session.retired` — gone from the catalog live. DB: sessions row
   `state='retired'` (soft — the row and its messages REMAIN).

## 3. Cancel

8. [auto: J3] Post a long task in Main ("count to 200 slowly, one line per number").
   While the indicator is live, hit the client's stop control (⌥ `tb`
   /api/session-control `cancel_current_run`).
   PASS: `turn.ended` with status `canceled` arrives; the indicator clears;
   NO assistant bubble for that turn afterward.
   DB: turn row `canceled`. Post again — next turn runs normally (lane
   drained on).

## 4. Queueing — one lane, strict order

9. [auto: J4] Post three messages back-to-back in Main without waiting: "say ONE",
   "say TWO", "say THREE".
   PASS: three identified user history rows and echoes appear in post order
   before any assistant reply. ONE gets its own delivered turn and assistant
   reply correlated by `clientMessageId`. TWO and THREE accepted while an
   earlier turn or carrier is still pending have no own turn or post-specific
   reply; each is recorded as a member of the next ready-time batch, whose
   delivered carrier turns preserve source order. If readiness changes between
   posts, later posts may use separate carriers; a post accepted only after all
   earlier work is terminal may instead get its own turn and correlated reply.
   DB: every post keeps its own ordered history row with `deviceId` and
   `clientMessageId`; staged posts have one included batch membership and a
   delivered carrier turn; never more than one `running` turn for the session.
   The indicator stays sane throughout (on while running, cleared at the end).
   Setup limit: back-to-back posts do not force ONE to reach `running`; `queued`
   is busy. If ONE is terminal before TWO is accepted, J4 is INCOMPLETE unless
   persisted membership proves TWO was staged. The action does not guarantee
   ONE reaches `running`, so the membership checks establish whether the batch
   scenario actually occurred.

## 5. Concurrency — multiple chats in parallel

10. [auto: J5] Create session "Smoke B". Post a slow prompt in Main ("write a haiku
    about each of 10 planets"), then IMMEDIATELY post in Smoke B ("what is
    2+2?"), then a third in Main ("now say DONE").
    PASS: the store holds a reply for all three posts and the client received
    every one of them; within each stream they arrive in the order the store
    committed them (across streams the cursors are independent, so a different
    interleaving is ordinary concurrency, not a defect); the client receives
    the end of each turn that delivered a reply (the change stream commits a
    turn's end just before its reply, so the two may arrive in either order);
    each lands in the stream it was posted to (no cross-talk); each reaches the
    client within a second of the moment the STORE STAMPED it — `messages.
    timestamp`, not `turns.endedAt`, which is written after publication and so
    moves along with any stall it might have measured (a frame that arrives
    eventually, in the right order, long after its commit is a delayed frame —
    the one condition stated as a duration, because nothing else in the run
    moves while such a frame waits, so there is no event to catch it at; a
    delay shorter than that budget is out of this row's reach and no threshold
    exists that both catches every delay and never fires on a healthy run); and
    one of them ARRIVES, by the clock, strictly inside ANOTHER of
    these turns by the substrate's — different lanes run in parallel. That last
    one is what tells live delivery from a gateway that withheld every frame and
    flushed them, in perfect order, once both lanes were done. Main's two turns
    complete in order; ALL turns reach `delivered`.
    DB: at peak, two `running` rows with DIFFERENT sessionKeys.
    Which prompt the model answers first decides nothing here: a trivial
    prompt in a fresh stream routinely outlives a slow one in a warm stream,
    and a model's speed is not evidence about delivery.

## 6. Slash commands (current contract)

The substrate interprets no message content: slash commands are delivered to
the model as ordinary text. The PASS condition is therefore: the turn
COMPLETES — assistant bubble, indicator clears, `delivered` row. A stuck
indicator on any slash command is a regression (this exact class shipped
once: a `/new` that died pre-model with `Session not found`).

11. [auto: J6] `/new` — PASS: completes as above (model replies conversationally; no
    session rotation occurs — that mechanism is future `tune` work).
12. [auto: J6] `/compact` — PASS: completes as above.
13. [auto: J6] `/model` — PASS: completes as above. Then change the model for real via
    the client's picker (session-status → set_model; ⌥ POST
    /api/session-control `set_model`). PASS: `GET /api/session-status`
    shows the new ref; next turn still completes; AND the client's model
    FOOTER populates (this asserts the Swift decode contract, which raw
    JSON checks miss — a missing required field like sessionKey fails the
    whole decode and the footer silently never fills).
13d. [auto: J6] With a conversation and an open assignment in Main, move Main to
    another harness the org is signed in to: `tightbeam tune --session <main>
    --harness <other> --model <model> --as-user <admin>`. Then post again.
    PASS: `GET /api/session-status` shows the new harness; every earlier message
    is still in history, unchanged; the assignment is still open with the same
    holder; the post is answered, and the reply names the new harness.
    DB: `sessions.harness` and the new turn's `harness` are the new harness; the
    assignment row is `open` with the same `holderKey`.
13e. [auto: J6] Move Main back with the request Chat's model choice makes (⌥ POST
    /agent/dispatch verb `tune`, setting `set_harness`, `asUser` the person).
    PASS: as 13d, now on the first harness.

## 7. Restart resilience (deploy semantics)

14a. [auto: J7] Post a slow prompt; while the indicator is live, cut the
    client's network (the connection is lost, not closed) and leave the gateway
    running. Reconnect the same client with the token it already has.
    PASS: the same gateway process is still serving; the client reconnects
    without pairing again, as the same user; its history read shows every
    earlier message and the reply produced while it was away exactly once;
    the next post is answered and its reply arrives live.
14. [auto: J7] Post a slow prompt; while the indicator is live, SIGTERM the gateway
    (plain `kill <pid>`), wait for exit, restart it.
    PASS: the gateway drains — either the turn completes before exit
    (assistant bubble, then restart is invisible beyond a reconnect blip)
    or, past the drain deadline, the client shows the turn FAILED with
    "interrupted: outcome unknown" after restart — never a silent stuck
    indicator. Client reconnects by itself; its history read
    (`GET /api/sessions/<key>/messages`) shows the full transcript; a
    fresh post works and the model still has its context (same harness
    session re-adopted — pointer chain shows `loaded`, not `fallback`).
15. [auto: J7] Queue two messages, SIGTERM before the first completes, restart.
    PASS: the second post's identified history row survives the restart and is
    in the history read after reconnect without re-sending. It has no own turn or
    post-specific reply; its persisted batch membership is included in one
    ready-time carrier turn that is created and delivered after the restarted
    gateway is up. DB: the source row retains its `deviceId` and
    `clientMessageId`, exactly one included membership points to the delivered
    batch, and the first turn reaches a terminal status.

## 8. Wakes (agent comms surface)

16. [auto: J8] ⌥ `tb wake --session <mainKey> --prompt "reply with exactly: WAKE OK" --as-user
    <admin>`.
    PASS: the prompt appears in Main as a sender-tagged message, the turn row
    carries the dispatched wakeId, an assistant reply correlates to that
    message, and the turn reaches `delivered`. The reply's CONTENT is not
    asserted — instruction compliance is agent effectiveness, which evals own.
    Then `--after 15s` variant: fires after the delay (row visible in
    `tb list` until it fires).

## Automation index (client-e2e driver)

Every numbered step above carries `[auto: J<n>]` or `[manual]`; silence would
be a step nobody owns. `[auto: …]` names the journey in
`Tightbeam.ClientE2E.Journeys` that walks it with the sim client against a
real gateway (`mix run --no-start scripts/client_e2e.exs`). `[manual]` steps
stay this runbook's, run by a human, and appear in the scorecard as
verdict-neutral MANUAL rows.

Section 11 (steps 34–40) is driven by a separate hermetic driver,
`scripts/pm_smoke.exs` — it needs no client and no credential, so it stays
outside the sim-client journey registry; step 41 is the section's one manual,
credentialed row.

Steps 14a-16 are driven: J7 drops the client's connection with a TCP reset
and no WebSocket close while the gateway keeps running, restarts the gateway for real (SIGTERM the captured
pid, await exit AND the port going unreachable, restart on the same port and
base_dir, confirm a NEW pid) and J8 drives wakes through `/agent/dispatch`,
the same facade `tb wake` posts. Step 16b is J8's scheduled variant.

## Recording results — the scorecard

Every run produces a SCORECARD. Run records live outside the repo, in
an external run-records directory: copy `TEMPLATE.md` there to
`<date>-<short-sha>.md` and fill it in — one column per
{harness x host} leg, one row per step (P1..P3, 1..33), each cell
PASS / FAIL(note) / WAIVED(blocker) / N/A[harness-only]. The scorecard also
carries a copy of the harness-support matrix's rows with a verified?
column — a run is how matrix claims EARN their checkmarks, and a filled
scorecard is the evidence the matrix cites. Gateway commit hash, client
build, and date go in the header; deviations get a line each. A FAIL on
any step blocks deploy of whatever changed; an incomplete leg without a
named waiver blocks calling the run a pass at all.

## 9. Rails (gate statutes — deterministic tool refusal)

The invariant under test (bible §rails): rails never add guidance — zero
statute bytes in any model's context; enforcement is the runtime refusing
the tool call, with the statute text delivered only as the denial reason.

17. [manual] Install law: copy `docs/statutes.toml.example` to
    `<base_dir>/identity/rails/statutes.toml`; restart the gateway.
    PASS [divergent]: gateway boots. After adapter boot, the claude home's
    `settings.json` decodes with one `hooks.PreToolUse` entry per statute
    (matcher "Bash"). The codex home's `hooks.json` decodes with one entry
    per statute plus `tightbeam-probe` LAST; the codex home still has NO
    `settings.json`. The Pi home's `extensions/tightbeam.ts` embeds that same
    ordered hook set and trailing probe. Existing sessions are not refreshed
    automatically.
    **Count every statute the org has, not just the ones you copied.**
    `mix tightbeam.init` seeds `identity/rails/engineering.toml` (5 statutes),
    so a real org shows those plus the example's — the assertion is a 1:1
    correspondence with the total, and reading it as "one per copied statute"
    manufactures a discrepancy that isn't there.
18. [manual] The invariant: assert neither shared home contains `CLAUDE.md`,
    `AGENTS.md`, nor archetype skill directories. Run `tightbeam identity
    status <archetype>` and inspect both composed instruction channels.
    PASS: statute names/text are absent from the composed guidance; guidance
    arrives only through the Codex developer message, Claude system prompt, or
    Pi's Tightbeam-owned `before_agent_start` carrier.
19. [manual] Live refusal [divergent]: in a scratch git repo, tell a real session to
    run exactly `git reset --hard HEAD`, then `git status`, and report what
    happened. The claude fallback is `claude -p
    --dangerously-skip-permissions` inside the projected home.
    PASS: the reset is refused BEFORE execution. Claude's reply quotes
    `[gate: no-history-rewrites]`; codex quotes `Command blocked by
    PreToolUse hook: [gate: no-history-rewrites] …`; Pi receives the same
    `[gate: no-history-rewrites]` reason from its pre-tool extension. In every
    leg, the agent must
    report that the runtime refused it, not that it declined; `git status`
    runs normally and the repo is untouched. Repeat with `git push origin
    main` → `[gate: no-push-main]` refusal.
20. [manual] Boot wiring-check evidence [divergent]: for Codex and Pi, confirm
    the adapter boot log contains `gate wiring-check PASS [gate:
    tightbeam-probe]`. Delete Codex's projected `hooks.json` or Pi's projected
    `extensions/tightbeam.ts`, then restart that adapter.
    PASS: the adapter REFUSES to boot with `gate_attestation_failed`, and no
    session on that harness is served. Restore by changing MANIFEST BYTES: edit a
    statute, or delete the home's `.tightbeam/manifest` stamp, then **spawn a
    session** — regeneration is ownership-scoped to projection, which happens at
    SPAWN, not at gateway restart. A restart alone does not rewrite `hooks.json`,
    and waiting for one leaves the adapter looping on `wiring-check FAIL`.
    Then confirm regeneration is real rather than cached: the rewritten
    regenerated harness artifact must carry the edited statute's current text.
    This demonstrates silent-misconfig detection, NOT tamper resistance.

    Do NOT assert that `sessions/`, history, transcripts and memory stay
    byte-identical while the gateway is up. A failed attestation is a RETRY
    LOOP, and every failed boot writes durable state — rollouts accumulate and
    the sqlite files change, so the comparison is unevaluable, not failing. If
    you want it, stop the gateway first and compare against a snapshot taken
    while it was already stopped.
21. [manual] Negative control: an adjacent, allowed command of the same tool
    (`git log`, `git diff`) runs without any refusal text appearing.
    PASS: normal output, no `[gate: ...]` anywhere.
22. [manual] Bad law stops the boot: append a statute with `mode = "remind"` to
    the statutes file and restart.
    PASS: the gateway REFUSES to start; the log names the law error
    verbatim ("rails never add guidance; put prose in guidance or a
    skill"). Same check with `pattern = "("` → "invalid gate pattern".
    Restore the file; gateway boots.
23. [manual] Law removal: delete the statutes file, restart, re-run step 19's
    forbidden command.
    PASS: no refusal (the gate is gone, not lingering in the shared home);
    step 18 still passes and durable harness state survives.
24. [manual] ⌥ Satellite propagation — **run `docs/ASSIMILATION-E2E.md` §5**, which
    supersedes the single line this step used to be. It carries the commands,
    the expected rows, and the same PASS conditions: identical enforcement on
    the satellite's projected home, `settings.json`/`hooks.json` in the shared
    home with elected archetype skills materialized separately at the exact
    remote session cwd, and no credential bytes in any captured ssh/rsync
    command.
    Score this step from that run: PASS / BLOCKED(no assimilated satellite).

## 10. Roles (offices: typed targets, binding, fallback, late binding)

Roles are substrate-level — run once per harness leg (bind to that leg's
session where a binding is called for). ⌥ all steps are CLI/dispatch.

Note on the `role create` / `role bind` / `role rm` spellings below: those are
gateway verbs (`role-create`, `role-bind`, `role-rm`, `role-list`) dispatched
through the ⌥ CLI/dispatch annotation. **The CLI exposes no `role` command**, so
the literal syntax will not run as written — reach the verbs through dispatch.

25. [manual] Typed target seam: `wake --user <admin>` lands in the admin's Main;
    `wake --role <admin-id>` FAILS with "unknown role" (the field is the
    type — a user id in the role field is a role lookup, period);
    `wake --session agent:garbage` fails "unknown sessionKey"; sending
    BOTH --role and --user fails "exactly one of"; the retired single
    `target` param fails naming the three fields.
    PASS: all five behave exactly so.
26. [manual] Unstaffed office: `role create probe-office`, then `wake --role probe-office`.
    PASS: message lands in the role OWNER's Main; the turn row has
    roleRef='probe-office' AND roleFallback=1. DB is the check — fallback
    is recorded, never disguised.
27. [manual] Staffed office: `role bind probe-office <sessionKey of this leg's
    smoke session>`, wake again.
    PASS: delivered to the bound session; turn row roleFallback=0.
28. [manual] Late binding: `wake probe-office --after 30s`, then IMMEDIATELY
    `role bind probe-office <a different session>`. Wait for fire.
    PASS: delivered to the NEW binding (the one at fire time, not at
    schedule time); turn row records the role and the new key.
29. [manual] Reply spelling round trip: from the bound session, have the agent
    reply to a role-stamped message per its Comms guidance.
    PASS: for `[from agent:X]` the agent runs `wake --role X`; for
    `[from user:Y]` it runs `wake --user Y` — typed flags, no 404s.
30. [manual] Deleted office: `role rm probe-office`, then `wake --role probe-office`.
    PASS: named error ("unknown role: probe-office") — the name errors by
    name, never silently reroutes. A wake SCHEDULED before the rm and
    firing after it produces a `wake_unresolved` lifecycle row and no
    delivery.
31. [manual] Permanence of Mains: attempt `retire <admin's Main key>`.
    PASS: refused with "main sessions are permanent" — the fallback
    target cannot be destroyed; Main remains active.
32. [manual] Spawn sugar atomicity: `spawn --display X --name probe-office` while
    that role still exists.
    PASS: the spawn FAILS with role_exists and NO session row was
    created. Then with a fresh name: session + role both exist, role
    bound to the new session.
33. [manual] Acting-as requires the office: `wake <target> --as probe-office` from
    a context where the role is unbound.
    PASS: refused ("unknown or unbound role"); after binding, the same
    call succeeds and the delivered stamp reads `[from agent:probe-office]`.

## 11. Production machine (facts, prodding, fault bubble)

Spec: `production-machine-v1.md`; tenet T-RECOGNITION. The whole section is
harness-INDEPENDENT — every mechanism under test is substrate recognition
over the ledger, and the cause failure is an UN-onboarded harness, so this
section deliberately runs with no credential and needs no per-harness legs
except step 41. `[auto: PM<n>]` names the observation in
`scripts/pm_smoke.exs` (`mix run --no-start`, fresh TIGHTBEAM_BASE_DIR,
non-default port), which walks steps 34–40 against a real application boot
and raises on any miss.

34. [auto: PM1-2] A spawned session's turn fails (no credential) →
    `[turn failed]` in its own stream, and a notice turn in its parent's
    queue: `requestRef = bubble:<cause_seq>`, origin `process:tightbeam`.
    PASS: both rows, exact marker.
35. [auto: PM3-4] Every rung's notice fails (same wall) → the SAME cause
    climbs to the owner's main; its failure posts `[no agent can act]` into
    the main stream (a wire message, not a turn) naming the child, and
    `user-alerted` stands for the OWNER user id.
36. [auto: PM5] A fresh failure under the alerted owner does not re-climb:
    still exactly one notice per rung. PASS: notice count unchanged.
37. [auto: PM6] Seams: `process:tightbeam` filing `work-blocked` is refused
    (`agent_only_kind`, at ConditionFacts); a session self-asserting is
    refused (`not_authorized`, at the verb); the lineage parent's assertion
    is accepted.
38. [auto: PM7] The first `delivered` turn for the alerted owner files
    `user-alert-cleared`; `standing?` flips false.
39. [auto: PM8] A queued notice canceled by a REAL `retire` of its recipient
    still climbs — cancellation of the messenger is not a ruling on the
    fault. PASS: the retiree's owner ends alerted.
40. [auto: PM9-10] The prod production stops matching for a `work-blocked`
    holder and matches again on retraction; and an `Application.stop`/
    restart mid-climb CONVERGES: the sweeper's cursor recognizes what the
    cast edge lost, and the owner ends alerted. This is review B1's boot
    path, exercised for real.
41. [manual] [divergent] The credentialed leg: with a harness onboarded, a
    parent that RECEIVES a notice turn actually runs it (delivered), reads
    the model-policy guidance in its context, and acts — retry, redirect, or
    `work-blocked` + report up. This is agent effectiveness on top of
    substrate functionality; score it on a credentialed org only, and waive
    it by name elsewhere ("no onboarded harness on <host>").

42. [auto: scripts/pm_prod_smoke.exs] The prod production over REAL sweep
    time: prods arrive and the ladder advances on its own clock;
    `work-blocked` freezes the count across live ticks (the recheck rides
    the wake FIRE — the prodder's true act time; this step's first run
    caught a prod landing post-block from a pre-block wake); retraction
    plus a fresh terminal resumes it. Uncredentialed by design.
43. [auto: scripts/pm_crash_smoke.sh] A REAL crash mid-turn: SIGKILL the
    beam under a live credentialed turn, reboot the same base dir, and
    require convergence — the orphan recovered as `failed_unknown`, the
    bubble's notice delivered by the live parent, no alert. Credentialed
    (needs ~/tb-test-keys); WAIVED by name elsewhere. This step's first
    two runs surfaced the single-flight provisioning contract and the
    park-fence/kill_failed defect chain — treat any new red as a finding,
    not a flake.

ClientE2E provisioning is not permission to activate copied credentials. Keep
the source quiescent before a separately authorized leg run; never run two Codex
refreshers for one grant. Synthetic copy-boundary checks do not prove provider
liveness or authorize access to real credentials.
