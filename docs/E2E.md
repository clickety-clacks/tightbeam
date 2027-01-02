# End-to-end harness

`scripts/e2e.sh` installs one Tightbeam package build into throwaway
sandboxes on a test host and drives it the way users and agents do: the
packaged gateway and CLI, the wire Tightbeam Chat uses (REST over HTTP and the
Firehose change stream over a WebSocket), and the
real `claude` and `codex` CLIs with the real ACP adapters the gateway installs.
No test fakes the thing it checks. A test may stand in for an outside party
only for a property wholly on Tightbeam's side, and is then tagged
`stands_in: <what>`.

## When it runs

- **Before a release:** the full suite runs on the release candidate's exact
  bytes, before the candidate goes to the user for install approval (see
  [RELEASE_TRAIN.md](RELEASE_TRAIN.md)). A candidate that fails does not go
  forward.
- **Major change:** its delivery owner labels the pull request `e2e:major`,
  dispatches `e2e.yml` with `select=major`, `package=build:<head sha>` and
  `change=<base>..<head>`, and reads the result before merging. This is a
  convention for people and agents, not an enforced check; the label triggers
  nothing.
- **Before turning on a major item's flag:** `select=flag:<name>`. The flag
  owner does not turn the flag on after a failed run.
- **Anything else:** optionally, `select=targeted` for the areas a change
  touches.

It never blocks pull request merges, commits or test deploys.

## Model sources

Each harness leg gets its model replies from one of two sources:

- **scripted** (the default for every area): the real harness CLIs and ACP
  adapters run, but each sandbox gateway runs in a loopback-only network
  sandbox with a local scripted model server, from a template base with the
  adapters installed and placeholder credentials and catalog seeded. No test
  credential is needed. Outside connection attempts are blocked and
  reported in the result; they never fail a test. The scripted component lives in `e2e/sandbox/` and
  `e2e/fake_model/`; until it is present, and on macOS for now, scripted
  legs are reported **not run**.
- **real**: the harness uses its test credential against the provider. `full`
  runs the short signed-in readiness/turn on Claude Haiku, plus Codex and
  Antigravity, with the provider's real catalog and credential check.
  Claude supports subscription or API-key credentials; the focused smoke
  selection requires a subscription. Antigravity has a real leg only (no
  scripted one): the pinned `agy` release, downloaded and checked like the
  gateway's own, with its Google sign-in in a private native home. OpenCode
  runs its real CLI against the local scripted backend only; it needs no live
  provider credential or OAuth enrollment. Turn traffic may pass through a
  recorder, and the result reports drift between real and scripted replies
  under `drift`; drift never fails the run.

## Running it

From GitHub (normal use), on the self-hosted `tb-e2e` runners:

```sh
gh workflow run e2e.yml -f package=candidate:<run-id> -f select=full
gh workflow run e2e.yml -f package=build:<sha> -f select=major -f change=<base>..<sha> -f platforms=linux
```

The workflow runs the harness from the commit the package was built from (the
candidate run's commit, the tag's commit, or the `build:` sha), so a package is
judged by the checks that existed when it was built. A consequence: a harness
fix made after a candidate is cut does not apply to that candidate's run. A
`file:` package names no commit and runs with the dispatched commit's harness.
A package built from a commit that has no harness is refused.

Outside `full`, a platform job whose run did not pass without anything
failing (exit 3, for example scripted legs on macOS before they can run there)
ends with a warning instead of a red job. A `full` run that did not pass is
always a red job. The status in `e2e-result.json` is the verdict either way.

Directly on a test host, for debugging (never on a production host):

```sh
sh scripts/e2e.sh --package candidate:<run-id> --select full --out /tmp/e2e-out
```

Options:

- `--package` — `candidate:<release-candidate.yml run id>` (the stage
  artifact, checked against its `SHA256SUMS`), `tag:<vX.Y.Z+N>` (the release
  assets, checked against the release's `SHA256SUMS`), `file:<path.tgz>` (a
  local tarball, checked against a `SHA256SUMS` beside it when there is one),
  or `build:<git sha>` (assembled from that commit in a scratch clone). Only
  `candidate:` and `tag:` packages are release evidence; the result says so
  for the others.
- `--select` — `full`, `major`, `flag:<name>`, `targeted` or
  `real:codex:steer-current-turn`, `real:claude:smoke`, `real:claude:first-run`,
  `real:claude:current-models`. Each
  `real:` selection prepares only its named harness and runs only its tagged
  journeys. The Claude selections preserve live Tour Guide semantics and
  exact premium model acceptance without running them in `full`.
  `real:codex:steer-current-turn` runs one journey only: a real
  Codex turn that a person steers; it passes only if the steered instruction
  takes effect in that same turn. It uses the Codex test credential, prepares
  only the Codex real leg and runs only that journey. It is not part of
  `full`. A missing
  credential or a journey that did not run leaves the run `incomplete` (exit
  3), which the workflow shows as a warning, not a pass; read
  `e2e-result.json`.
- `--change BASE..HEAD` — the change whose paths select areas.
- `--area a,b` — areas to add.
- `--jobs N` — tests run at once (default: a quarter of the host's cores).
- `--out DIR` — where results go.

## Areas and selection

Each test belongs to an area. `e2e/areas.toml` maps repository paths to areas;
a change selects the areas its paths match, using the base commit's copy of
the map.

- **core**: boot and pair, one turn, an upgrade, one wake. Boot and pair also
  checks that the package tarball and the package directory the gateway runs
  from ship no developer-only files: no `release-install/` kit, no
  `harness_bundle.json` and no `provider_literal_sites.txt`. The upgrade starts
  the previous release's package (the newest published stable release older
  than the package under test, skipping prereleases and do-not-install
  releases; fetched with `gh` and verified once per run), gives it chat
  history, a paired device, the harness sign-in and open work, stops it, and
  starts the package under test on the same base and port. History, sign-ins
  and open work must survive and Main must answer again; if the previous
  release cannot be fetched, the test fails. A `candidate:` or `tag:` package
  must take over the base by itself, through its release provenance. Other
  packages carry no such authority, so the test authorizes the exact build
  transition with `TIGHTBEAM_LIVE_BASE_TRANSITION`, as an operator would. In `full`, also one real signed-in turn per harness,
  while `real:claude:current-models` runs one real turn on each of Claude Opus 5.6 and Claude Sonnet 5.6, spawned with an effort, which the
  live catalog must list with all five efforts and a 1M-token context.
  Part of `major` and `full`.
- **identity** (upgrade): the same previous release, driven through its own
  CLI, learns a kungfu bundle; the package under test is started on its base
  as core's upgrade does, then `identity relearn` and `identity apply --all`
  run. Every archetype must be served the package's own Harklight sections of
  the operating manual, with no earlier text of a section the release changed.
- **converse, streams, cancel, queueing, concurrency, slash-commands,
  restart-recovery, wakes**: the client journeys J1–J8 of
  [SMOKE.md](SMOKE.md).
  J1 also sends an image and a text file in one message: the agent must read the
  file, the model must be given the image, and both must download unchanged.
  J2 also approves a second person's device and has both people post in one chat:
  each must see both posts, with the right sender, and both replies, live and in
  history. J6 also moves a session that has a conversation and an open assignment
  to the other harness with `tightbeam tune`, and back with the request Chat
  sends: history and the assignment must survive, and the scripted model server
  must see each next turn come from the new harness's CLI.
  J7 also loses the client's connection mid-turn while the gateway keeps
  running: the client must reconnect without pairing again and find the reply
  made while it was away exactly once, then get the next reply live.
  J5 matches observed assistant messages to stored rows by stream and server
  message ID, including replies to a queued post's batch carrier. A stored
  hook-trust warning must arrive once with its own sequence number. J5 uses
  the ordinary answers for Main's order and the live-delivery checks.
  On the Claude leg only, wakes also has agents wait for a fact, for the end of
  their own turn and for another assignment to close. Each wait must stay
  pending until that happens, then wake its agent in a turn that names the
  event, not the fallback. Completing an assignment must wake its opener.
  On the Codex leg only, wakes also sends plain wakes to an agent that is
  idle, running a turn, and holding a turn queued behind a usage limit: the
  idle agent gets its turn at once, and the others' wakes stay pending with
  no turn until the open turn ends, then arrive once.
  On the Claude leg only, converse also signs a fresh install in through
  `tightbeam onboard anthropic` (a Claude subscription) and requires its first
  Claude `spawn` to be placed, both when the sign-in leaves a login file and
  when it leaves none (as a macOS Keychain sign-in can). That session must then
  answer on the token the sign-in left: from the file, and on macOS from a
  Keychain. Claude Code on Linux keeps a login only in its file, so there the
  no-file case ends at placement. claude.ai's browser
  sign-in is stood in for by a wrapper around the real `claude` CLI. Signing in
  again on a rejected shared login, with an API key and with a subscription,
  must mark its account signed in and run the messages held meanwhile.
  A first Antigravity sign-in through `tightbeam onboard antigravity` must run a
  session that answers from the login home the sign-in made; only `agy --login`
  is stood in for, and the model takes a placeholder key, not the sign-in's token.
  It also holds Antigravity on a usage limit, once with provider accounts
  turned on after the hold (the upgrade order) and once with them on from the
  first start, restarts the gateway during the hold, and requires the held
  message and one queued before the restart to run after the reset, the queued
  one with exactly one answer of its own. The hold must lift, and the queued
  message start, no earlier than the reset Tightbeam recorded for the limit. An
  Antigravity agent moved to an added account must keep its conversation and run
  on the added account's engine, with no failed close recorded for the
  conversation it left. A close that succeeds leaves no record there; that the
  conversation is closed on the account it leaves is asserted on the wire in
  `test/session_account_pin_e2e_test.exs`.
  On the Codex leg only, converse also starts the gateway on a Codex
  subscription login whose access token the account model list answers with
  401, and requires the adapter's bundled Codex to renew the login, the leg to be
  ready and a Codex `spawn` to be placed; a login whose renewal is refused must
  still be reported as rejected, and signing in again must clear that and run
  the messages held meanwhile. It also requires the listed Codex models to
  be the bundled engine's when `codex` on `PATH` is another version or absent,
  and the `CODEX_PATH` engine's when that is set. A session on a second Codex
  account whose conversation was created but never prompted must get a fresh one
  after a gateway restart, with its waiting message run there once. With no
  shared Codex login, a signed-in added account's models must be listed, and
  sessions must run on it pinned, unpinned and moved from Claude; it must not
  clear a shared login's rejection. It turns
  Fast on and off for
  a Codex session on the real adapter and requires the session status and the
  speed Codex asks the model for to follow, including for a session that starts
  on Ultrafast. A usage limit the model server answers with must put the
  Codex route on hold at once, and so must one that meets Codex's start-up
  check after a gateway restart: the messages sent meanwhile must run once the
  account has usage again, or on a second account that has room. An agent whose wake or dispatch brief fails on a
  rate limit that is not a used-up account must be told it was not delivered.
  A turn Codex fails for another reason (the model
  is unsupported or overloaded, requests are throttled, the context is full)
  must show that reason once, must not be sent again and must not hold the
  route. When a record saved alongside an answer fails, the answer must still be
  saved once and reach the open chat, and an answer that cannot be saved must
  never leave its turn delivered. OpenAI's account model list and sign-in token
  renewal are stood in for by the scripted model server, and its device sign-in
  by a placeholder `codex login`. A test module limits itself to some
  harness legs with `use Tightbeam.E2E.Case, harnesses: [...]`.
  Once, on the Codex leg, a `local-openai` sign-in must succeed when temporary
  folders with the names an older gateway gave its sign-ins can't be written to.
  Also on the Codex leg, a route held after a usage limit must be released by a
  recovery turn on the engine sessions launch, with a `codex` on `PATH` that
  does not offer the model and with a host `CODEX_PATH` setting.
  On both legs, with two accounts signed in, an account that runs out must hand
  its agents to the one with room, with no hold. When no account has room, or
  automatic switching is off, the hold must stay while usage is out, lift by
  itself when usage returns, and let the queued messages run. A message refused
  on both accounts, once or repeatedly, must then have its answer in the chat
  exactly once. With the `docs/saved-rules` capacity and recovery rails
  installed, remaining usage dropping through 20% and 5% must prompt the
  session each rail names once, readings further down nothing more, and a
  rise back through 50% once. While the harness is held on a usage limit no
  recovery prompt is sent; once the hold lifts the owner's Main gets one for
  the episode, still one after it resolves. While another hold (an
  unclassified outage) also stands on the harness, that rail stays quiet, and
  it prompts once when the last hold lifts. On Claude, a usage limit hit again
  after its reset is a new episode, with its own prompt. Without the rails,
  none of these prompts anyone. With every account out, each account limit
  that clears prompts the session the example account rail names once. An agent moved between accounts while a background task it
  started is still running must keep its conversation, leave one copy running,
  and not be woken by the end of the task. In restart-recovery, agents on two accounts must keep their account
  and conversation through a gateway restart, and answer the messages it
  interrupted once each. When one agent's dispatched assignment is still
  running after a shorter drain, the stopping gateway must itself end its turn
  as `failed_unknown` from the adapter's outcome (read from the stopped store
  before the next start, so recovery at that start does not count), send the
  brief to the model no second time, and ask the agent that dispatched it once
  whether to send it again; the assignment stays open with its holder, which
  goes on answering. The same must hold for an assignment the user dispatched
  to an agent with no parent, with the user's Main asked instead. Also in restart-recovery, on the Claude leg, a
  stopped store is given the older unconstrained `turns.triggerSource`
  column with synthetic history: the next start must build the partial index
  of unrecognized values, read through it when it checks the stored values,
  turn the one historical value on user turns into `human`, and reuse the
  index on the start after. A store with two unrecognized values must be
  refused, with nothing changed. Index build and start times are printed,
  not asserted.
  Every test gateway starts with provider accounts on, as a working
  installation runs them. A test that needs them off sets
  `TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED` to `0`.
  Pi has no scripted leg; the **pi-launch** area covers its turn, usage hold,
  account move and restart with provider accounts on. Antigravity is covered
  for a turn, a usage hold and a restart on the host's own login, and for a
  move to an added account, signed in with `tightbeam onboard antigravity` and
  the same stand-in. `agy` keeps the turn that starts a command open until the
  command ends, so no background command outlives a turn to wake an old copy. None of these is
  covered for Cursor, which has no CLI or stand-in here.
- **opencode**: an OpenCode agent on a local fake model, so it needs no
  harness leg or credential. The tests install the OpenCode release the
  adapter names from npm for the run. An agent must stream text before its
  command runs, take a `tightbeam tune` mid-turn, and keep its conversation and
  open assignment through a tune and gateway restarts. A used-up plan and a
  rejected key must each end the turn at once with their own failure, and work
  must resume once it is over. A rail must refuse a command
  before it runs. The archetype sandbox must hold, here and on a satellite over
  ssh. Adding OpenCode to an installation with another harness must leave the
  default harness, and spawns and tunes that name only a model, as they were.
  The real OpenCode CLI executes a shell command against the scripted backend;
  subsequent requests must carry its tool output through gateway restarts
  and model tunes. No live OpenCode provider leg or API key is used.
- **harklight**: the Harklight compatibility harness in
  [compat/harklight](../compat/harklight/README.md), run unchanged against
  the package under test, the published Harklight Server release marked
  latest (tarball checked against its `SHA256SUMS`) and the `harklight-agent`
  bundled in the package as the Agent under test. It runs the compatibility
  set and the long scenarios listed in `e2e/harklight_test.exs` (among them
  `setup-naming`, which connects Tightbeam to the self-hosted Server through
  browser setup, `accounts`, another person's account and reset recovery, and
  `decision-relay`, the decision-request relay round trip) one after another,
  and records one result row per operation, named
  `<run>: <operation>`. Its session's model is a local fake on Tightbeam's
  local-model provider, so it needs no harness leg or credential and runs
  even when no leg can. The run's `harklight` block records the Server tag
  and sha256, how the Server was brought up (Harklight's shared e2e stack
  fixture from that release when it ships one), the bundled Agent's version
  and sha256, and the Chat window: the Server's real window, so the long
  scenarios take about half an hour.
  - A run that writes no operations, or a test that times out or dies before
    writing them, still leaves a row (`not_run` or `fail`) for that run.
  - On Linux, a `harklight` row that is `not_run` (for example, a package
    with no bundled Agent) makes a `full` run `incomplete`.
  - `shared-feed` tests an Agent feature that needs a bundled Agent 0.2.22
    or newer. For a package that bundles an older Agent, its run is recorded
    as `not_applicable` with that reason; from 0.2.22 on it runs and counts.
  - `setup-naming` needs a bundled Agent 0.2.28 or newer, and `accounts` and
    `decision-relay` 0.2.30 or newer; for an older one each is recorded as
    `not_applicable`. All three need the stack fixture from the Server release.
  - The Harklight releases are Linux x86_64. On another platform each
    harklight run is recorded as `not_applicable`, which never affects the
    status.
- **first-run**: the first-run journey, on the Claude leg
  (`e2e/first_run_test.exs`, steps in `e2e/support/first_run.ex`). It does not
  run `tightbeam setup`, which would install user services on the test machine;
  it makes the calls setup makes, in setup's order. A fresh installation (its
  database born with no identity tree, so the Tour Guide first run is pending;
  no users, sessions or credential) enrolls the local device and signs in with
  the packaged `tightbeam onboard anthropic`. Seeding Main
  (`POST /api/setup/main-session`) must create the Tour Guide as Main's child,
  with the `tour-guide` archetype and role. With the gateway ready for turns,
  the packaged `tightbeam onboard --first-run`, run on a pseudo-terminal as a
  person runs setup, must print and open the Tour Guide's link, exactly
  `<chat>/tuner?session=<key>` with the key percent-encoded, print
  `Bookmark <chat>/tuner to find your agents again.`, and start the welcome. The person reads the conversation over
  the gateway's REST wire and writes through Chat. The welcome must name the
  Tour Guide and Main, ask something, and not pitch Uncle Enzo (naming it as one
  example of a kungfu is allowed), with Uncle Enzo not yet learned. The person
  then names a goal that is not software, which must get no Uncle Enzo offer;
  asks for software, which must get the offer; declines it; makes the same
  software ask to Main, which must offer it too; and asks the Tour Guide for
  software again, which must get the offer again. Uncle Enzo must be learned
  only after the person agrees. Once the
  person names a project, a session with the `uncle-enzo.exec` archetype must
  exist, and the project-ready fact, filed by the Tour Guide, must name it. The
  Tour Guide's Markdown link must open exactly that session: Tuner opened on
  it, or the single conversation on this gateway.
  The waiting `onboard --first-run` must finish and print and open the exec's
  Tuner link. Then the link must work: Chat serves its page and opens the exec's
  conversation, and a message sent through Chat gets the exec's reply. Links
  are followed in the real Tightbeam Chat server, from the Chat release marked
  latest (checked against its `SHA256SUMS`, as setup checks it), run on a free
  port with the variables setup gives it. claude.ai's browser sign-in and the
  person's web browser are stood in for. A second scripted test runs
  `onboard --first-run` without a terminal, as a coding agent runs setup: it
  must finish at once with exit 0 without waiting for the project, print the
  Tour Guide's Tuner link and the bookmark line, open no browser, and the
  Tour Guide must still receive the welcome and answer it. A third (case 6)
  has the provider refuse the welcome turn, so the turn fails; the person's
  first message must then get the general welcome. On the scripted model, the Tour
  Guide's work is its own shell tool calls to the packaged CLI (`learn`,
  `spawn`, `condition`), and the conversation's checks show only its
  plumbing. What the models were given is checked instead (the scripted
  server's `probes`): the model request for the welcome must carry the
  installer's general welcome (with the Chat root and the project-ready
  fact's kind), the Tour Guide's guidance with its tour for a person who
  writes first and its software offer, and the Uncle Enzo bundle description;
  Main's answer to the software ask must carry Main's software offer; and in
  case 6 the request for the person's first message must carry the tour. Like setup, the test takes
  whichever Chat release is marked latest, so a new Chat release can change
  its result. In `real:claude:first-run`, a real Tour Guide and Main hold the conversation,
  where the offer checks show the behaviour; after the yes the person answers
  what the Tour Guide asked, and outcomes are judged rather than wording. A
  second real test runs case 6 with no welcome sent: the real Tour Guide's
  answer to the person's first message must be the general welcome.
- **workspace-cleanup**: retired-session storage through the packaged CLI.
  A retired workspace holding unpushed work, a linked worktree made before the
  workspace moved and one whose repository is gone moves whole into its
  archive and stays held, reporting each repository's real state; its
  recorded artifact moves with it and stays readable; acknowledging the work
  lets cleanup finish in the archive. Held moves cut short, one unrecorded
  and one stopped while removing its source, stay held. The session's real harness history
  moves into its archive, while a thread a live session points at stays in
  place. Rows an older release left stuck or finished before history moved
  are brought forward on upgrade. An archive record from before the archive
  directory was configured is settled once, and `workspace-cleanup status`
  and `doctor` answer promptly over thousands of cleanup rows.
- **archetype-sandbox** (scripted, Linux): with `TIGHTBEAM_ARCHETYPE_SANDBOX`
  on, a Claude and a Codex agent of an archetype with `[sandbox]` run a probe
  with their shell tool. They must reach what the archetype grants, the gateway
  through the `tightbeam` CLI and their own files, and nothing else: not an
  unlisted domain, a direct connection, a raw socket, another agent's workdir or
  conversation, the user's home, a denied or read-only path, an unlisted variable or a process
  outside, a host's socket or a namespace of their own. The same probe from an
  agent without a sandbox must reach those, except the unlisted domain and DNS,
  which the scripted network has not got.
  An agent that rewrites its account's hooks and settings, plants links where
  its grants lead and moves its own folders must change nothing outside and gain
  nothing at its next launch, while a renewed token still reaches the account.
  Agents of a sandboxed archetype that is renamed must not run.
  Retiring the agent must end every process of its sandbox, and archive its
  conversation before its private home goes. An agent keeps its
  conversation when it restarts and, except on Codex, when its archetype gains
  or loses `[sandbox]`; there the new conversation is handed the
  history. A host whose `bwrap` cannot make a sandbox or is too old
  (stood in for) refuses the agent and says why, without holding up other agents
  on the host,
  and with the flag off the manifest is refused. The host needs `bwrap` and
  `socat`. A sandboxed Claude agent also runs on a satellite, a second base
  directory behind its own `sshd` on the same machine: launched over ssh, it must
  reach the gateway by an address that is not loopback and run a turn, reach
  neither that address directly nor the gateway's files nor the satellite's
  account homes, come back after a gateway restart, and leave no process once
  retired. That test's gateway runs beside its scripted model server without the
  loopback-only network sandbox, which could reach neither the satellite's `sshd`
  nor the advertised address. On macOS the satellite test belongs to
  **archetype-sandbox-macos**, and the area's other tests do not run.
  **pi-launch** runs the same kind of probe from a Pi agent over a
  real network, with the sandbox runtime installed by the gateway,
  both on the gateway's host and from an added account on a satellite.
- **workdir-other-disk** (scripted, Linux): an agent whose workdir is a link to a
  folder on another disk starts, uses the `tightbeam` CLI and reads a file sent to
  it. This holds with archetype sandboxes off, and with them on for an agent of an
  ordinary archetype and one of a sandboxed archetype. A link planted at the
  sandboxed agent's session file must be replaced, not followed, and that agent
  must keep its conversation when the gateway restarts. With the artifact store
  on a 1 GiB disk of its own, an agent's recorded file must be stored and read
  back with the default free-space floor (10% of that disk), and must be
  refused once `TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES` asks for more than the
  disk holds.
- **archetype-sandbox-macos**: an archetype's `[sandbox]` on macOS
  ([SANDBOX.md](SANDBOX.md)), on both legs. An agent of an ordinary archetype
  and one of a sandboxed archetype run the same script of checks on one gateway.
  Everything must work for the first. For the second, only its grants, its workdir
  and temporary files, the gateway, git and Python may, and a granted GitHub sign-in
  must work: not other domains, ports
  or files, the Keychain, other processes, host sockets or undeclared variables.
  Its conversation must survive a gateway restart, and retiring it must end every
  process of its sandbox. Links the agent plants, folders it closes and folders it
  tries to swap for links must neither grant it anything at its next launch nor
  prevent that launch, and a sign-in renewed inside must reach the account, whose
  own hooks, settings and instruction files must stay as they were. Retiring the
  agent must archive its held work and conversation. An agent whose archetype gains
  and then loses `[sandbox]` must enter and leave it, on Claude in the same
  conversation and on Codex in a fresh one handed the history. A host
  whose sandbox runtime cannot be installed must refuse the agent by name. On the
  Claude leg, sandboxed agents whose sign-in is only in the Keychain must be
  refused with the reason, open no incident, and leave an ordinary Claude agent
  answering. A sandboxed Claude agent also runs on a satellite, a second base
  directory behind its own `sshd` on the same machine: it must reach the gateway
  by an address that is not loopback, come back after a gateway restart, and be
  refused only once the satellite itself has no sign-in file. The same leg runs a
  sandboxed Antigravity agent, on the pinned `agy` with a placeholder key. Apart
  from the satellite test, which **archetype-sandbox** runs on Linux without its
  Keychain part, the modules have no tests on Linux. **pi-launch** covers Pi, on
  macOS too. Cursor is not covered.
- **pi-launch**: needs no harness leg. The packaged gateway boots with its
  base directory under a package.json that says `"type": "module"`, and a Pi
  agent spawned there answers a turn. Its model is the e2e fake model on
  Tightbeam's local-model provider and its pi CLI is the one the Harklight
  compatibility harness pins, so it needs no credential. With provider accounts
  on, several Pi sessions answer side by side on the shared login and on an
  added account. While they run, an account cannot be removed, and replacing
  its key stops them and starts them again on the new one. With both accounts
  out of usage, the hold must lift at the earlier of their resets and the
  waiting messages run. Signing in again on a shared login that needs a
  sign-in runs the messages held on it. A Pi agent moved to the added account
  keeps its conversation and leaves no process on the shared login, and agents
  on each account answer a message running at a gateway restart and one
  waiting behind it, each with exactly one answer linked to it. Pi has no background tasks, so there is no
  late task to wake an old copy.
  It also adds a satellite, a second base directory behind its own `sshd` on
  the same machine, signs Pi in there, and checks that Pi answers, comes back
  after a gateway restart and stops, with provider accounts off and on.
- **satellite-cli**: needs no harness leg. The package boots as a release (a
  `build:` package is given provenance for its own build in a copy), and the
  CLI copy the gateway installs in `<base>/bin` carries `.tightbeam-build`.
  Run from that copy, `assimilate` ships the CLI to a satellite with its
  marker, and `update-clients` replaces a satellite CLI on an older build of
  the same version, then reports it already current.
  A satellite left on old ACP adapters is brought to this gateway's pins by
  `update-clients`, on its disk and in the command's report. An ordinary Claude
  agent placed there then answers a turn through the updated adapter, without
  the gateway installing one of its own. The real Claude CLI and adapter run on
  the machine's own network; the model and the API-key check are scripted.
- **select-cjs**: needs no harness leg. The package's `tightbeam-select` runs,
  both directly and as `node tightbeam-select`, from an install root under a
  package.json that says `"type": "module"` and from one with no package.json
  above it.
- **user-accounts**: an agent session and a person change and read users'
  lists of accounts on other services through the packaged CLI. The agent
  reads its own user's list without naming the user, each change shows on the
  next lookup, and the lists survive a packaged restart. It runs on the Codex
  leg only.
- **verified-account-groups**: one actual provider account, signed in on the
  gateway's machine and on a satellite (a second base directory behind its own
  `sshd`), under a default login on one and a named login on the other. A Codex
  sign-in observes a workspace, not an account, so every such login must read
  as unresolved over `GET /api/accounts/verified-groups`, with membership
  incomplete. Two logins in one workspace with equal usage, confirmed as
  separate accounts, must read as two groups. An administrator then confirms
  the aliases through `POST /api/accounts/verification`; each account must then read as one
  operator-verified group, and a second account whose usage reads the same must
  stay a separate group. The found default login may be confirmed by its
  explicit null `signedInAt` (leaving the field out must be refused);
  withdrawal returns it to unresolved, and signing it in through Tightbeam ends
  a renewed confirmation. Logins whose credential names no workspace stay
  unresolved. The route must refuse another user's and an agent session's
  credential and a stale login; a standalone confirmation must replace an
  earlier one and withdrawal must return its logins to unresolved. Signing a
  confirmed login in again, or removing one, must end its confirmation for
  every member, and a removed registration must leave the snapshot. A metered
  API-key registration, stored while the gateway is stopped as an earlier
  sign-in left one, must neither appear nor make membership incomplete. As an
  integration server runs it, from an empty working directory with
  `--as-process`, `tightbeam accounts verified-groups --json` must print the
  same snapshot, and `tightbeam capacity watch --json
  --include-membership-changes` must print a capacity snapshot line once
  subscribed and after each operator change, login replacement and removal,
  though usage did not change. A second watch reaches the gateway through a
  relay (`e2e/support/firehose_class_filter.py`) that withholds every
  `capacity.changed` frame and renumbers the stream, so its line after each
  operator-only change can only come from the membership invalidation; the
  relay's count of WebSocket connections must stay at one, so no reconnect
  printed it. Usage is tracked per allowance: one registration, unchanged and
  still signed in, is moved by the administrator to an allowance metered on
  its own and then back. Each binding, the first included, must give it a new
  `allowanceRevision` in the snapshot, and reads must leave it unchanged. A
  Codex usage read observes a workspace, not an allowance, so its usage must
  appear on the ordinary cache read without a revision and never on the native
  one (`refresh=cache&verifiedAllowance=true`, the opt-in watch's read). No
  binding change may clear the ordinary reading. The membership-only watch
  line, watches that reconnect after the relay injects a sequence gap or
  `reload_required`, a fresh watch and the direct native read must give it no
  sample, plan or usage time. A read that started before a move and finishes
  after it must be refused. A failed read after it must leave the native read
  empty and the ordinary read on its last reading. The scripted server holds
  and fails usage reads on request (`usage_barrier`, `usage_unavailable` in
  `e2e/fake_model/fake_model.py`). The snapshot must read back the same after
  a gateway restart and a new client connection. Stored ordinary usage
  stamped with the current revision, as an earlier build stamped it, must stay
  on the ordinary read and off the native one. No adapter yet proves which
  allowance a reading measured, so the collector's qualification of a reading
  is covered by the route tests. Instead, while the gateway is stopped, the
  disposable state is given the native proof such a reading would leave, at a
  usage no read produced. The native read and the watch, once it reconnects by
  itself, must give that proof under the snapshot's revision. A newer unproven
  read must change only the ordinary read. A further move must clear the proof,
  keep the ordinary reading, and leave the earlier line's revision unmatched.
  No account name or identity may appear in the snapshot. Every login is signed in through the
  packaged `tightbeam onboard`, with the Codex browser sign-in stood in for.
  Provider-scoped account proof and cross-provider refusals are covered by the
  route tests, not here. It runs on the Codex leg only.
- **work-item-trace**: `tightbeam work-item-trace` reads back a work item whose
  assignments were opened by a person, an agent and a process, which records no
  opener. Every assignment and its progress must be in the result. It runs on
  the Claude leg only.
- **rules**: an organization's own rule that a review must come from a
  different AI vendor than the writer's, from the examples in
  `docs/saved-rules`, against real Claude and Codex sessions. Without the rule
  nothing is refused. With it, a same-vendor review is refused at completion
  and a cross-vendor one passes. A writer moved to the other vendor, and back,
  is refused with a reviewer on either. A reviewer asked to move during the
  turn it files in keeps the vendor it filed on. When custody moves to another
  session, the earlier holder's vendor still counts and the new holder's
  earlier turns do not. Turns outside the time the
  assignment was open do not count, and a verdict with no recorded vendor is
  not refused. A rail in the organization's identity must refuse a Codex and a
  Claude agent's shell call before it runs and give the agent the rail's own
  text, while the same command on another file runs. With `subtree_rules` on, a
  rule saved with `tightbeam rule set` must apply at once, its edit must
  replace it and `rule withdraw` must end it, with no gateway restart.
  It runs on the Codex leg only and uses both harnesses.
- **updates**: the built-in `tightbeam/updates` sentinel, against a release feed
  stood in for by the scripted model server. On a fresh installation, and on one
  upgraded from the previous release, it must be running with nobody having
  enabled it, and wake Main once for a newer release, with both versions, the
  release's link and how to upgrade. Checking again and restarting the gateway
  must not wake Main again, and a prerelease must not wake it at all. Disabled,
  it must stay off through a restart; enabled again, it must report the release
  published meanwhile. Checks are forced by starting the sentinel; its hourly
  repeat is not covered. It runs on the Claude leg only.
- **steer-current-turn**: a person steers a message into the turn Main is
  running, while its shell command waits, on the Codex leg (Codex is the one
  harness that steers), sending it as Chat does (the operator bearer with
  `asUser`). Session status must report steering supported and the
  running turn; a steer must return its receipt for that turn and arrive on the
  Firehose as a `message.created` upsert in that turn, a text steer and a
  picture-only steer both. The model must be given both in the same turn, which
  then answers and ends with no turn added; a post sent meanwhile must still
  wait and run in its own turn after it. A repeat returns the same receipt; a
  reused ID with other text, an ordinary post reusing a steer's IDs, a wrong
  turn and an ended turn are refused, and none of these reach the model. The
  IDs of a steer refused for a wrong turn may be used again. Steered messages
  carry the same sender as the person's ordinary post. The transcript must
  hold each steered message once, in its turn. A steer sent while the final
  answer streams, with no tool call after it, must reach the model before that
  turn ends or be refused and never reach it, and the next turn must not take
  it in. On the Claude leg, and for an OpenCode agent, session status must
  report steering unsupported and a steer, with or without a picture, must be refused with
  nothing reaching the model, leaving the turn and the message waiting behind
  it unchanged. Chat's stop-then-send fallback is not driven.
  `--select real:codex:steer-current-turn` instead runs only a real Codex
  turn that must follow an instruction steered into it.
- **customer-boundary**: needs no harness leg. Check A from
  [RELEASE_TRAIN.md](RELEASE_TRAIN.md) runs on the built package and names its
  SHA-256 and source commit. A copy with an unresolved command and internal
  record identifier in shipped guidance and a skill must fail, including with
  partial or wrong-file approvals. Rewriting the command and exactly approving
  the record identifier clears it. The journey also checks that both native
  candidate proofs require Check A and promotion requires installer verification
  without Check B inputs or a reader job. It exercises the workflow's approval
  and soak shell gate with an approved exact +9121-style candidate, then rejects
  mismatched or missing install approval, mismatched soak SHA and failed soak.
  No release is dispatched. Check A needs network access for public links.
- **guidance**: needs no harness leg. It fails when the run's
  change touches agent-facing code (`paths` in `[area.guidance]`) but no
  guidance (`guidance` in the same table). The failure tells the author to
  update the guidance if needed and at minimum bump the date in
  `guidance-last-updated.txt`. The change compared is `--change`, or for
  `full` the changes since the previous release; with neither, this checkout
  against its merge-base on `origin/main`.

A selected area without tests is listed as such, never as passed.

`full` runs every area on every applicable scripted harness, plus the routine
real legs. The focused `real:` selections above run separately. `major`
runs the changed areas plus core. `flag:<name>` runs the areas listed in the
**E2e areas** column of [feature-flags.md](feature-flags.md), with that flag on
in every sandbox gateway (`true`, or `1` for a flag whose parser takes `1`); a
listed area that has no tests yet is reported, and the rest run. A setting
that is not an on/off switch (a mode, a cap, a raw value) has no single "on"
value, so `flag:` refuses it. `targeted` runs
only the changed and named areas.

### Pi and Cursor

Pi and Cursor have no harness legs; their currently shipped versions are
already cleared. The **pi-launch** area above runs a Pi agent on a fake
model to check that it starts; it is not a signed-in Pi test. Their adapter code, version pins, patches and
launchers map to `manual:pi` and `manual:cursor` (the shared harness registry
counts only when the Pi or Cursor entry itself changes). When the change range
modifies one of those (for `full`, the changes since the previous published
release, skipping pre-release tags such as a failed candidate's), the summary opens with **Needs a real signed-in Pi/Cursor test**,
naming the harness, files and package sha256, and `e2e-result.json` carries
the same under `manual_checks`. Nothing else raises it: not a full run on its
own, and not an unchanged version. It never affects pass or fail. Whoever
records the result passes it to the release owner, so someone with a
signed-in Pi or Cursor can test that package.

## Sandboxes

Every test gets its own directory with a scratch `HOME`, `TMPDIR` and
`TIGHTBEAM_BASE_DIR`, and a reserved loopback port. Inherited `TIGHTBEAM_*`
and `RELEASE_*` variables are removed before anything starts. The gateway is
started from the extracted package with `bin/tightbeam-gateway` and stopped
with the packaged `tightbeam-gateway stop` against the sandbox base. The
gateway installs its ACP adapters with npm at boot, as it does for a user.
The CLI looks for `.tightbeam-session` only inside the run directory
(`TIGHTBEAM_SESSION_DISCOVERY_ROOT`), so a run started from, or with
`TB_E2E_SCRATCH` inside, an agent's session workdir never reaches that agent's
gateway. The workflow checks this on every run: it starts the run under a
decoy `.tightbeam-session` and fails if the decoy's listener is contacted.
A failed test's logs and a copy of its `state.db` are kept under
`OUT/evidence/`; credential homes are never copied out. The `e2e.yml`
artifact carries that directory as `evidence.tar.gz`, because some kept file
names contain characters an artifact upload refuses. Whenever the harness
ends, including when it is interrupted (a cancelled workflow, a timeout) or
dies on its own, `scripts/e2e.sh` stops any sandbox gateway still running with
its packaged stop, ends anything still running from the run's scratch
directory, and removes it.

## Test hosts

A `tb-e2e` host needs, on the runner user's PATH: the Erlang and Elixir
versions in `.tool-versions`, Rust per `rust-toolchain.toml`, node and npm,
python3, git, `gh`, `sqlite3`, `shasum` (used when assembling a `build:`
package), and current `claude` and `codex` CLIs.
`$HOME/.config/tightbeam-test/env.sh` is sourced when present.

Test credentials live in an owner-only directory named by `TB_E2E_KEYS`:

```text
$TB_E2E_KEYS/claude/.credentials.json   Claude Code credential
$TB_E2E_KEYS/claude/kind                subscription or api_key
$TB_E2E_KEYS/codex/auth.json            Codex credential
$TB_E2E_KEYS/codex/kind                 subscription or api_key
$TB_E2E_KEYS/antigravity/antigravity-oauth-token
                                        Antigravity's Google sign-in
```

The selections require these credentials (only the listed legs are prepared):

| Selection | Live legs | Credential |
| --- | --- | --- |
| `full` | Claude Haiku, Codex, Antigravity | Claude subscription (Max intended; API key also supported), Codex sign-in, Google sign-in respectively |
| `real:claude:smoke` | Claude default Haiku preflight and one gateway turn | Claude `kind=subscription` required before any provider probe; Max must first be enrolled by the operator |
| `real:claude:first-run` | Claude Tour Guide and Main | Claude subscription with access to the journey's models |
| `real:claude:current-models` | Claude exact Opus/Sonnet acceptance | Claude subscription with access to those exact models |
| `real:codex:steer-current-turn` | Codex steer journey | Codex sign-in |

For a short sign-in check after operator enrollment, dispatch:

```sh
gh workflow run e2e.yml --ref <branch> -f package=build:<full-sha> -f select=real:claude:smoke -f platforms=linux
```

This prepares only Claude's default Haiku credential preflight and the core
signed-in gateway turn. It does not run the full suite, Tour Guide or premium
model tests. For `real:claude:smoke`, a missing, rejected or non-subscription
credential produces `nothing_run` and exit 3. Actions reports this as a warning
and the job can be green; consume `e2e-result.json` and require `status` to be
`passed` before claiming sign-in validation. An API key is rejected before any
provider probe for this selection. Other Claude legs (`full`, first-run and
current-models) retain API-key compatibility as well as subscription support. Credential enrollment and runner
availability must be arranged before dispatch. Credential enrollment is separate
from this check. Renewed Claude subscription
sign-ins are preserved by the probe and sandbox write-back lifecycle described
below.

The Antigravity file is the one the pinned `agy` writes at
`$HOME/.gemini/antigravity-cli/antigravity-oauth-token` when a test Google
account signs in with `agy acp --login --disable-telemetry`, run from a scratch
`HOME` with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true`. It needs no `kind` file.

These are used only by real legs, and only read, except that a refreshed
Claude subscription, Codex or Antigravity sign-in is written back in place.
The credential probe and sandbox teardown preserve renewed Claude subscription
credentials (including Claude Max) in `$TB_E2E_KEYS/claude/.credentials.json`.
Only a changed, valid `claudeAiOauth` record with nonempty `accessToken` and
`refreshToken` strings and a future `expiresAt` timestamp (milliseconds) is
written back. Missing, empty, corrupt, invalid, unchanged and `api_key`
credentials leave the stored file untouched. Replacement uses an atomic rename
and mode 0600, as for Codex and Antigravity. Real Claude subscription legs run
one at a time within a run so copies do not renew the same token concurrently.
Use test accounts only.
The runner's synthetic Claude write-back regression journey can also run without
provider access: `elixir e2e/checks/claude_writeback.exs`. Run it in an isolated
test environment. It supplies its own credential writer and temporary sign-ins,
exercises probe cleanup and sandbox teardown, and never loads runner credentials.
Before a run with real legs, each harness makes one minimal request through
its own CLI, from a scratch home with a scratch copy of the credential. A real
leg whose credential is missing, rejected or out of quota is reported **not
run** with the CLI's own message, prominently, and does not stop the run from
passing. For Antigravity the message also carries the provider's answer from
`agy`'s log (for example `invalid_grant`), because `agy` answers a refused
sign-in by offering an interactive one. A pinned `agy` that cannot be
downloaded or fails its checksum is not a credential problem: that leg fails.

Environment settings:

- `TB_E2E_MODEL_<HARNESS>` and `TB_E2E_EFFORT_<HARNESS>` (for example
  `TB_E2E_MODEL_CLAUDE`) choose each harness's model and effort. The defaults
  are the cheapest models that can run a turn.
- `TB_E2E_HARNESSES=claude` limits a run to the listed harnesses. In `full`,
  an excluded harness's legs are not run, so the run is `incomplete`.
- `TB_E2E_SCRATCH` is where sandboxes go; otherwise the runner's temp
  directory.

## Moving unit tests to e2e tests

The operator's direction is to move most unit tests to functional e2e tests,
area by area. Each step adds e2e tests for an area, shows each one fails when
the behavior it covers is broken, and deletes only the unit tests those e2e
tests demonstrably cover, with a map from each deleted test to the e2e test
that covers it. Unit tests remain for properties wholly on Tightbeam's side
that are hard to stage end to end (races, ordering, crash and durability),
for pure functions with large input spaces, and for release-fixture
migrations.

## Results

`OUT/e2e-result.json` records the package sha256 and source, the selection,
the host OS and architecture, harness CLI versions and models, each test's
area, harness, model source, result (`pass`, `fail` or `not_run`), duration and evidence
path, and the Pi/Cursor banner. `OUT/summary.md` is the same for people; the
workflow also shows it on the run page and uploads `OUT` as an artifact.

The run's status is one of:

- `passed`: something ran and nothing failed; in `full`, every leg ran except
  real legs without a working test credential;
- `failed`: a test failed, or the scripted model source failed to prepare
  (in any selection);
- `incomplete`: a `full` run in which nothing failed, but a leg did not run
  for another reason (for example, scripted legs that cannot run on this
  host), or a test or check recorded `not_run` (for example, the harklight
  area on Linux). A `not_applicable` row does not count. Not a pass;
- `nothing_run`: no test ran. Not a pass.

Each leg that did not run is listed at the top of the summary with its reason.
`scripts/e2e.sh` exits 0 for `passed`, 1 for `failed`, 3 for `incomplete` or
`nothing_run`, and 2 when it refuses its arguments or the package.

For a release candidate, the dispatcher records the Tightbeam fact
`tightbeam-e2e-full-passed` or `tightbeam-e2e-full-failed`, scoped to the
candidate's Linux tgz sha256 (`package.candidate_linux_sha256`), with the run
ID, commit and summary link. The harness itself records nothing outside
`OUT`.

## Performance measurements

The separate [E2E performance workflow](../.github/workflows/performance.yml)
runs nightly from `main` on a Linux E2E runner. Start it on demand with
`gh workflow run performance.yml --ref main`. It uses the scripted model
server and a disposable populated SQLite database.

The run summary and uploaded artifact include measurements, collection
errors, and the source and shared runner revisions. Use the samples and
report to track trends across comparable runs. The workflow applies no
performance thresholds and is separate from PR checks and release E2E.
See [the adapter notes](../perf/README.md) for workloads and metric definitions.

The CLI/gateway integration journey in `test/sentinel_subscriptions_test.exs`
also runs Uncle Enzo's shipped `build-watch --once` against an isolated
running-version endpoint. It checks that publication and mismatched builds
leave an assignment-linked wait pending, while an exact product/tag/commit
match fires it once. Supplied verifier measurements exercise report custody,
idempotent evidence dispatch, verdict/completion, and the owner's remaining
open request and repair handoff for a remaining regression or an old browser
asset. These supplied measurements test the recording workflow; they do not
measure a deployed product or establish recovery on a deployment.

## Antigravity terminal recovery companion

`test/antigravity_quota_fence_e2e_test.exs` extends the gateway journey for
cancelled turns and empty replies after permission refusal. A scripted ACP
peer drives the real adapter and gateway settlement path. The assertions cover
`failed_unknown`, visible failure markers, useful partial output, one actionable
notice to the assignment dispatcher, retained custody, and no replay even after
a later completed turn. A refused command with a useful completed reply remains
a delivered control; the permission callback must still report cancellation.

This companion checks Tightbeam's side of the ACP boundary. It does not establish
real provider permission behavior or reproduce an incident on a live host. Run
it with `scripts/verify_mix.sh test/antigravity_quota_fence_e2e_test.exs` inside the
approved disposable runner with the suite's release CLI prerequisites. It
complements the packaged restart-recovery journey in `e2e/account_restart_test.exs`.
