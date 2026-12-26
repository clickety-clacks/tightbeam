# Tightbeam x harklight-agent compatibility check

Runs a Tightbeam package against a `harklight-agent` binary and a published Harklight Server, with
throwaway accounts and scratch directories, and reports pass/fail per operation. No login is used:
the scratch session runs on Tightbeam's local-model provider, answered by a fake model.

    d=$(mktemp -d)
    ./fetch.sh --tightbeam latest "$d/tb"
    ./fetch.sh --agent latest "$d/agent" && tar -xzf "$d"/agent/*.tar.gz -C "$d/agent"
    ./fetch.sh --server latest "$d/server"
    ./fetch.sh --legacy "$d/legacy"
    ./run.sh --tightbeam-package "$d"/tb/*.tgz \
             --agent-binary "$d"/agent/*/harklight-agent \
             --server-tarball "$d"/server/*.tar.gz \
             --legacy-dir "$d/legacy" --out "$d/out"

`--server-version X.Y.Z` can replace `--server-tarball`.

In the compatibility set, the person's bounce deadline is set to seconds: a request nobody opens (a full bounce)
and one the person opens but does not act on (a soft bounce) each give the sending session exactly one wake with
the text for its kind, and the gateway records each advisory as acknowledged (`bounce.full`, `bounce.soft`,
`advisory_ack`).

Optional: `--baseline-agent-binary` adds the in-place upgrade from that Agent and back
(`direct-sends` needs it: there it is the other Agent of the support window);
`--person-binary` names the Agent that acts as the person (needed when the one under test lacks the
person commands, 0.2.16 and older); `--pi-prefix` reuses an installed pi CLI; `--sender-prefix P` makes the run send as `Pcompat` and
`Plegacy` instead of `compat` and `app:compat` (for example `app:tightbeam-e2e/<run-id>/`).

`--stack-fixture PATH` brings the Server up with Harklight's shared e2e stack fixture
(`fixtures/e2e-stack/stack` in a Harklight Server release) instead of this harness's own bring-up:
`stack up`, `enroll`, `start`/`stop`, and `upgrade --via` for the protocol-0.1 messages. With a
sender prefix, the legacy Agent identity is granted `Plegacy`. `result.json` versions then add
`server_bring_up` and `server_package_sha256`, and `logs/` gets the fixture's `server.log` and
`fixture.log`. Without it nothing changes.

Needs: Linux x86_64 with glibc 2.39, bash, python3 3.12+, node 22+, npm, openssl, curl, ps, pgrep.
Network: the npm registry (the pi CLI, and the harness adapters the gateway installs on boot).

Output: `OUT/result.json`, one `COMPAT <operation> PASS|FAIL <detail>` line per check, `OUT/logs/`.
Exit 0 only if every operation passed; an operation that did not run counts against the result.
Every Tightbeam CLI the harness starts looks for `.tightbeam-session` only inside `OUT`, so `OUT` may sit
anywhere, including inside an agent's session workdir, without reaching that agent's gateway. The action
in this directory checks this as the `scratch_only` operation: it runs the harness under a decoy
`.tightbeam-session` and fails the cell if the decoy's listener is contacted.
Without `--legacy-dir` the two pre-0.2 message rows are `not_run`.

## Cells: the action and the reusable workflow

`action.yml` (and `.github/workflows/harklight-compat.yml`, which calls it) runs one cell: one Tightbeam,
one Agent and one Server. Its `scenarios` input (`scenarios` in the workflow) is a comma-separated list,
`compat` by default; each scenario is a separate harness run in the same cell:

- `compat`: the compatibility set above, with `--legacy-dir`.
- `agent-upgrade`: the in-place upgrade (`--baseline-agent-binary`) from this cell's Agent to the
  current Agent release and back. It needs `agent-release` to be an older Agent release tag; otherwise
  its row is `not_run`.
- `incompatibility`: the reports described under Opt-in scenarios, with the Agent 0.1 release that
  `fetch.sh --legacy` downloads as `--mismatch-agent-binary`.
- `direct-sends`: that opt-in scenario, with the other Agent of the support window as
  `--baseline-agent-binary`: the newest Agent release in `window.mjs harklight-agent` that is not this
  cell's Agent, as the e2e suite picks it.
- any other name: that opt-in scenario (`--scenario NAME`), for example `shared-feed`.

`cell.json` keeps one entry per scenario in `scenarios` (`name`, `passed`, the number of operations and
those not passing) and every operation in `operations`, each with its `scenario`. The compatibility set
keeps its operation names; another scenario's operations are named `<scenario>/<operation>`. The decoy
check (`scratch_only`) covers the whole cell. A cell passes only when every scenario passed, and
`supportEvidence` is true only when the cell ran `compat`. `declare.mjs` lists a version as supported
from cells whose `compat` scenario and `scratch_only` check passed; the other scenarios are report rows
and never remove a version (Harklight Release's ruling; a change to this rule goes back to the release
owners). A cell that runs only `incompatibility` never counts.

Tightbeam's release candidate runs Agent {previous, current} × Server {previous, current}, and the
Agent it ships against both Servers, each with `compat,direct-sends,shared-feed`; the previous-Agent
cells add `agent-upgrade`. One more cell runs `incompatibility`; its label does not start with
`candidate-`, so publishing does not read it. Every cell is report only.

## Opt-in scenarios

`--scenario NAME` runs one long scenario instead of the compatibility set, with its own operations.
The compatibility cells never run these.

- `asks`: requires an Agent and Server with `ask` support. An exact `--ask` value survives
  sending, revision, answering, a Progress update, retraction, and settling a send after its
  response is lost.
- `quiet-conversations` (about thirty-five minutes): several conversations are opened and answered.
  Chat right after an answer and nine minutes after it reaches the sending session; fifteen minutes
  after the last answer every listener process is gone and the conversations are finished; a gateway
  start starts no listener for them; conversations an earlier gateway left marked active are each
  started once, read and finished by a gateway start; a new request in a finished conversation
  listens again and its answer is delivered; and Chat sent inside the Server's window while the
  gateway is down for the whole fifteen minutes arrives after the start, before that conversation
  is finished. Listener processes are counted with `ps`.
- `pending-answer` (about five minutes): the gateway runs with `TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED=true`,
  its focus follower on as by default. For three conversations whose position is set back while the gateway is
  stopped (never opened, an unservable saved position, and an earlier conversation that opens only by
  `harklight-retry`), the person sends Chat and answers before the gateway starts. Each waiting Chat and each
  waiting answer reaches the sending session exactly once, the earlier conversation shows nothing before its
  retry, and a further restart replays neither. An answer waiting when the gateway restarts is delivered once by the
  gateway's own startup recovery. With the gateway running, a conversation whose listener cannot start (the Agent
  refuses `listen` for it until the gateway's retries have backed off past a minute) gets no turn for the person's
  answer; once the Agent works again, its session's `harklight-listener-restore` (`requested`) starts the listener
  at once and the answer arrives exactly once, well before the gateway's next retry would. The Server runs with
  `ATTENTION_SERVER_TEST_PROGRESS_REMINDER_MS`, so a Progress message not updated by its due time (half a minute)
  gives its sender exactly one reminder wake, which the gateway acknowledges. With two open decision requests and
  no briefing for either, `harklight-briefings-catchup --limit 1` admits one and stages the other, and
  once the person's app has reported its focus, `harklight-show` reports `sent` or `held`. Agent 0.2.21, whose `focus --follow` marks answers delivered,
  fails this scenario; 0.2.22 and newer pass.
- `refused-receipt` (about six minutes): the Server refuses the handoff receipt (400 `unsupported`) for
  a request answered by its automatic default, and for one answered on the connection that sent it. The
  gateway tries each once, ends it, and `harklight-ack` says Harklight refused it. A held receipt is not
  tried until `harklight-ack` settles it. A row an earlier gateway kept retrying ends after one
  attempt and stays ended across a restart, as does one refused as 409 `not_answered`. A receipt
  refused for a key conflict completes under a new key, and one sent while the Server is down keeps
  its key and journal and completes when the Server is back.
- `threads` (about two minutes): `harklight-send --thread` stores the value on the message exactly as given,
  and the message keeps it when it is revised, when its Progress is updated, when the person answers it, and
  when its send lost the response and was settled. A send without `--thread`, and the settlement of one
  that lost its response, report the thread the Server assigned as a top-level `thread` with the Agent's
  `thread_reminder` naming it; a send with `--thread` reports neither. Against a Server older than 0.2.95,
  which assigns no thread, the result carries neither; an Agent older than 0.2.52 does not report the
  assigned thread, so its `send.thread` and `settle.thread` rows fail and name both versions.
- `shared-feed` (about seven minutes, needs Agent 0.2.22 and Server 0.2.49 or newer): the gateway runs with
  `TIGHTBEAM_HARKLIGHT_SHARED_FEED=true`, its focus follower on as by default. Three sessions open eighteen conversations; there is one
  listener process for them throughout and the gateway's open file handles do not grow with them.
  The stream declares the sender its conversations were started under: Chat on one of them is marked
  delivered, Chat on a conversation another system started on the same connection is not, until that
  system reads it itself; and a conversation started under a second sender makes the stream declare both.
  A conversation on a second account gets a second stream, one per account. Answers and Chat reach
  the session that sent the request, Chat sent while the gateway was down arrives once, what waits
  in two sessions after an unservable position is recovered in one all-sessions read per account,
  and after the Server's Chat window it refuses further Chat. Each answer reaches the gateway with
  the Server's Chat close time, and the gateway finishes the conversations past it and no other.
  The scenario starts the Server with a three-minute Chat window
  (`ATTENTION_SERVER_CHAT_WINDOW_MS`). A Server older than 0.2.47 has neither the setting nor the
  close time: it keeps its ten-minute window and the two close checks fail. A Server older than 0.2.49
  does not take the stream's declaration, so the stream does not start.
- `setup-naming` (a few minutes, needs Agent 0.2.28 or newer and the released Server's
  `--stack-fixture`): two setups run through `tightbeam harklight-agent setup --server`. A fixture owner signs in over verified HTTPS, checks the exact name on the consent page, and chooses Connect. The Server reports
  `Tightbeam on <short hostname>` for the default and the chosen name for `--label`.
  Both connections keep the same local account key and separate identity and state directories.
  Browser setup is complete when Connect is confirmed, the Agent reports approved enrollment,
  and the native identity can read its connection from `/v2/me`. If setup emits a test
  question, the scenario verifies it in the person inbox and answers it.
  This scenario uses the actual bundled Agent, which must match `--agent-binary`; it does not
  replace it with the compatibility recording shim.
- `accounts` (about five minutes, needs Agent 0.2.30 or newer and the released Server's
  `--stack-fixture`): the gateway's own connection is made with `tightbeam harklight-agent setup --server`,
  approved in the browser, in identity and state directories its environment names outside the Tightbeam base,
  with no CA or port override. A second Server person and a second Tightbeam user follow. That user runs `tightbeam
  harklight-connect` against the self-hosted Server, the person approves it in the browser, and the user
  chooses it with `harklight-default` and records it with `user-account-add harklight`. A session of that user
  finds the account in `tightbeam user-accounts` and sends to it: the message is in that person's feed and not
  the gateway owner's, and the person's Chat and answer each wake that session exactly once. The user's send
  without `--account` reaches that person, the gateway owner's send without `--account` still reaches the owner,
  and the gateway process is the same throughout. After a gateway restart, and then after a Server restart,
  with no other action, Chat on the conversation opened before reaches its session once and new sends on both
  connections round-trip. Reset A wipes the Tightbeam base and keeps the Agent identity, Reset B deletes
  Tightbeam's Agent identity and state and the Server owner revokes that connection; after each, the documented
  steps alone (`add-user`, `onboard`, `spawn`; for Reset B the same `tightbeam harklight-agent setup --server`
  and a gateway start) make a send's Chat and answer wake the sender once again.
  Throughout, the person's own `harklight-agent` (`--standalone-agent-binary`, default `--agent-binary`) runs
  beside Tightbeam on the same machine and Harklight account. It is set up first, with its own
  `harklight-agent --account claude-code setup --server` approved in the browser, into its default directories in
  the home directory the gateway also uses. In that home, `~/.claude` and `~/.codex` exist, and the real Claude
  Code and Codex CLIs must be on the harness's PATH (a run without them fails `side.setup`); Tightbeam's CLI is
  on its PATH too. Setup must install its skill for both. Its reply service runs in the foreground with the service manager stood in for.
  A decoy `.tightbeam-session` sits in that home directory, watched with inotify. Checks:
  - Tightbeam and the person's Agent each start a conversation and the person Chats and answers on both: each
    side is served only its own, and the person's Agent's Chat is not marked delivered until its own read.
  - With Tightbeam wholly stopped (the gateway and its conversation listeners, which otherwise outlive it), Chat
    on Tightbeam's conversation stays waiting through the person's Agent's read of every conversation and is not
    served to it; the gateway's start hands it to Tightbeam's session once.
  - Tightbeam's documented setup, Reset A and Reset B leave the person's Agent's directories (its journal
    included), skills, unit file and binary unchanged; its reply service is frozen meanwhile, so any change is
    Tightbeam's.
    The person's Agent running setup again leaves Tightbeam's identity, state and base directories unchanged.
  - After a gateway restart, a reply service restart (`restart.agent_service`) and a Server restart, and after
    each reset, the person's Agent still sends and reads its Chat with no other action, and Tightbeam never sees it.
    Around the reply service restart, a Tightbeam session sends with the person's Agent (as the Agent's Tightbeam
    skill says): the restarted service, with no other action, delivers Chat to that session exactly once on the
    conversation started before the restart and on a new one.
  - Nothing opens or reads the decoy session file, and nothing connects to the listener it names.
- `decision-relay` (about eight minutes, needs Agent 0.2.30 or newer and the released Server's
  `--stack-fixture`): the decision requests Tightbeam files while every coordinator is held go to the owner's
  Harklight through the bundled relay. Two admin users each get a session of a `deliverator` archetype on
  Codex, whose model requests go to the e2e scripted model server (`e2e/fake_model/fake_model.py`, so this
  scenario needs the whole checkout) with a placeholder API key. The server answers them with a used-up plan,
  so Tightbeam holds the Codex route and files a request per admin, five minutes apart, each offering "retry
  now". Tightbeam's recovery check runs Codex with `--ignore-user-config`; `CODEX_PATH` pins the gateway's own
  Codex with that one option removed, as `e2e/codex_recovery_engine_test.exs` does, so the check also reaches
  the scripted server. With no Harklight connection the relay says it is off and sends nothing. After
  `tightbeam harklight-agent setup --server` and a gateway restart, the open request reaches the owner's inbox,
  still exactly once after another restart. The owner's tap is recorded once as the ruling (one
  `escalation-ruled` fact, by the relay program, Harklight result `applied`); the raiser of these requests is
  Tightbeam itself, so no session is woken. The next request still goes out after gateway and Server restarts.
  Moved with `TIGHTBEAM_DECISION_RELAY_HARKLIGHT_ACCOUNT` to a named account set up the same way, the relay
  sends that request from the named connection, takes the default connection's message down, and records the
  tap there once (Harklight result `applied` again). That tap is "retry now", made once the plan has usage
  again and while Tightbeam's own next check of the route is at least a minute away: the request records the
  hold's recovery cycle, that cycle's one check starts after the tap and before its scheduled time and succeeds,
  Codex runs for the check exactly once (counted by the pinned engine), the hold is resolved, and each held
  coordinator's turn then runs once and is answered once.
- `agent-upgrade` (a few minutes, needs `--baseline-agent-binary`): the in-place upgrade from the
  baseline Agent to `--agent-binary` and back, the same checks the compatibility set adds when given a
  baseline.
- `incompatibility` (about twenty minutes): three gateways, each with a Main session seeded the way
  `tightbeam setup` seeds it. In the first two, the Agent under test answers `--version` with 9.9.9, a
  version outside any compatibility statement, and does everything else itself: Main gets exactly one
  "untested Agent" FYI, across a gateway restart that asks the Agent its version again, no incompatibility report, and Chat and an answer
  still reach the session. One runs with the listener's defaults (`incompat.untested_notice_default`),
  the other with `TIGHTBEAM_HARKLIGHT_SHARED_FEED=true` (`incompat.untested_notice`). The default row,
  and `incompat.mismatch_report`'s check that the report names the Agent's version, are red for a
  Tightbeam package without work item wi_121753a8 (PR #1655, on main, not yet in a release): before it,
  the default listener does not ask the Agent its version. In the third, a conversation is opened with the Agent under test, then the
  installed Agent is replaced by one that runs `listen` with `--mismatch-agent-binary` (the real Agent
  0.1.16, which refuses the listener's flags) and everything else with the Agent under test. After a
  gateway restart Main gets exactly one incompatibility report (a blocker) naming the refused flag, and
  ten minutes later the conversation's receiver gets its stopped-listening notice carrying the Agent's
  own refusal text, which shows in that session's transcript.
- `agent-stderr` (a few minutes): the Agent under test runs behind a wrapper that writes, on stderr
  before every command, the note an upgraded Agent writes when it cannot refresh its Harklight skill.
  A request sent through Tightbeam and a revision of it must still commit and reach the Server:
  Tightbeam decodes an Agent command's stdout alone.
- `direct-sends` (about ten minutes, needs Agent 0.2.39 or newer and `--baseline-agent-binary`): sessions send
  with their own `harklight-agent`, so Tightbeam has no record of the send, and the Agent's reply service (run in
  the foreground, with the service manager's commands stood in for) delivers each Chat and answer. An Agent before
  0.2.51 hands it to `tightbeam harklight-capture`; 0.2.51 and newer, when the gateway advertises
  `wake-successor-v1`, send a keyed plain wake (`tightbeam wake --key [device id, event]`) to the sending session.
  Each event's delivery is read from the gateway's own records (exactly one wake, to the intended session and no
  other, checked when it arrives and again at the end of the run) and must be the one the Agent that started the
  conversation uses: a conversation started on the older Agent keeps capture after the Agent is upgraded in place
  to the newer, whose new conversations use keyed wakes, and the same keyed wake sent again returns the first
  wake and makes no second turn. Chat wakes the sender once and a reply sent as the delivery says (the command
  in a capture wake, or the Agent's Tightbeam skill for a keyed wake) reaches the person, and the session reads
  the conversation back (`tightbeam harklight-read` for capture, `harklight-agent read --session --snapshot` for keyed, as
  that skill says); an answer shows as
  handed and then its result; Chat sent while the gateway is down arrives once after the start; after the reply
  service restarts, with nothing else done, Chat on an existing and a new conversation still arrives; and a send
  whose response was lost and then settled still gets its replies. A sender that has retired is replaced by
  its parent (retired before or after its first reply), by its nearest living ancestor when its parent has
  retired too, by its owner's Main when no ancestor lives (the scenario creates Main as `tightbeam setup` does),
  and a retired product owner that is a child of Main by Main. The two deliveries differ for a sender whose
  office passed to an heir: a capture goes to the heir, a keyed wake to the nearest living ancestor. The
  retirement cases run on the older Agent's delivery in the first gateway and the newer's in the second.
  Tightbeam's own Agent never listens to those conversations, reports their handoff or ends them. One sent
  through Tightbeam stays open beside them, so the shared stream is up, and works as before; each Chat and
  answer still makes one turn. The set runs with a listener per conversation and again with
  `TIGHTBEAM_HARKLIGHT_SHARED_FEED=true`. In the e2e `harklight` area the second Agent is the support window's
  other release (`window.mjs`): the current one, unless the package bundles it.
- `direct-service` (Linux only; run it only on a disposable machine with an SSH server, from a login
  session rather than a user service): the same direct sends, but nothing is stood in for. Setup installs
  and starts the Agent's reply service in the machine's real systemd user manager with no input, and the
  service runs under the user manager rather than any shell. A person's answer wakes the sending session
  exactly once, by whichever delivery the Agent uses. Then the user manager exits and a new login (SSH to
  the same machine with a throwaway key) starts it again with the service, and another answer again wakes
  the session exactly once, with no answer delivered twice. The scenario installs a user unit, restarts the
  user manager and briefly adds its throwaway key to the user's authorized keys.
  On macOS the same scenario uses launchd. Run it over SSH as a disposable user who is logged in at the
  Mac's desktop. Setup is given no input and must install the Agent's LaunchAgent plist in that user's
  `~/Library/LaunchAgents` and load it into the desktop session. The reply service must run under launchd
  rather than any shell. A person's answer must wake the sending session exactly once. Then the scenario
  logs the desktop session out (`launchctl bootout gui/<uid>`) and waits up to thirty minutes for a person
  to log the user in at the desktop again. launchd starts the service from the plist as part of that
  login, and another answer again wakes the session exactly once, with no answer delivered twice. The
  Server package has no macOS build, so `--server-tarball` takes the same Server tag built on the Mac and
  laid out as its package.


### Mementos released-package qualification

`run.sh --scenario mementos` exercises the actual Tightbeam package, its bundled
Agent and the supplied released capable Server. It verifies exact ordered and
duplicate strings on FYI and ordinary Progress sends, keep/replace/clear for
revise and Progress updates, legacy omission, saved named-account routing,
Agent readback and absence from person item/entry reads. Metadata-only revise
omits title and metadata-only Progress omits percent/stage; ordered, empty-string
and clear updates must advance only the agent revision while preserving Seen,
person request revision, title/report and conversation entries. Tightbeam message
writes use the bundled Agent; the test observer uses the person browser API.
No search path is added. Use the normal package, Agent and Server arguments
above and retain their exact package provenance and hashes.

This scenario is opt-in. Use the pinned published Agent and a compatible
published Server, retaining the exact archive hashes. The actual bundled Agent
is preserved and must match the supplied released binary; it is not replaced
by the compatibility recording shim. Controlled test frames do not establish
released-package support.

The scenario requires the released Server's `--stack-fixture`. It passes the
documented `up --env ATTENTION_SERVER_SIGN_IN_S1=1` startup option to its fresh
scratch Server before enrollment. It does not change any production authentication. The observer trusts the
fixture CA and verifies its hostname using the fixture's X.509 profile.
Its person observer signs in as a genuine browser through the published owner CLI and
`/sign-in/code`, using the documented person API version. One-time code and
session bytes remain private and are never included in trace/results. All
Tightbeam message mutations still use the bundled Agent. The browser consumes
an inbox snapshot and starts its feed at the first page's revision, then sets
Seen through the viewed endpoint with the current person request revision.
It compares complete person item and entries
responses and the person change feed after each metadata-only mutation. Person
request revision, Seen, title/report, conversation entries and feed head must
stay unchanged while the Agent revision advances. Before checking feed silence,
the same person feed must advance for the test item's viewed event as a positive
control. The observer uses a person
browser session; it does not claim native-device enrollment. Legacy device
enrollment and Agent read/listen cannot establish person-feed omission.

A prepared browser fixture does not establish package support; retain the
actual run result and exact input hashes. Notification/push queue preservation is upstream
Server-owner evidence unless a separate push fixture actually exercises it;
this scenario does not register a push device or prove notification delivery.
Retain the exact released Server evidence with package qualification and do not
report it as a result of the controlled Agent test.

To requalify a corrected Server's Progress behavior, use
`--scenario mementos-progress` with the same package arguments. It runs the
same fixture and strict assertions for Progress send, ordinary updates and
metadata-only replace/empty/clear on both accounts. It does not rerun FYI/revise
or legacy omission and does not credit those operations as part of that scoped
result; retain the full journey's evidence separately.
