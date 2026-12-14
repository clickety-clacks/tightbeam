# Feature-flag register

A flagged feature can be enabled on a designated installation for testing.
Shipping builds keep their opt-in gate during testing and soak. Only a flag that
improves efficiency or correctness and has run on a live installation becomes
default-on; new features stay off by default. A feature is
released when the temporary flag and its obsolete off-path are removed after
a successful soak or explicit release approval from the product owner.

## Requested features behind a flag

The **E2e areas** column lists the [e2e](E2E.md) areas that exercise a flag.
`scripts/e2e.sh --select flag:<name>` runs those areas with the flag on. The
flag owner fills it in; a dash means no area is registered yet.

| Flag | Owner | Testable | Removal condition | E2e areas |
| --- | --- | --- | --- | --- |
| `TIGHTBEAM_KNOWN_MODELS` | Gateway harness owner | Off by default. Set `TIGHTBEAM_KNOWN_MODELS=true` at gateway startup to use the packaged advisory catalog. When Claude subscription catalog retirement is reported explicitly, compaction and session effort use bundled metadata even with this flag off. | Reassess after packaged acceptance and release soak. | — |
| `TIGHTBEAM_KNOWN_MODELS_REFRESH` | Gateway harness owner | Off by default. With the packaged catalog enabled, set `TIGHTBEAM_KNOWN_MODELS_REFRESH=true` to enable credential-free site refresh after its endpoint is approved. | Keep remote refresh an explicit opt-in. | — |
| `harness_switch_context_enabled` | Harness-switch delivery owner | Enabled by default since v0.1.17+5741. Builds with the runtime setting accept `TIGHTBEAM_HARNESS_SWITCH_CONTEXT_ENABLED=false` in the gateway startup environment to opt out of new portable handoffs. | Remove after accepted real-provider A2 soak verifies visible history, portable context, destination fit and once-only pending delivery. | — |
| `harklight_multi_binding` | Tightbeam Harklight integration | Off by default. Builds with the registered ledger migration key briefings by request and binding, so independent bindings for one request are available as an opt-in: set `TIGHTBEAM_HARKLIGHT_MULTI_BINDING=true` at gateway startup. With the flag off, a request keeps one binding. Existing bindings remain available when the flag is off. | Remove after the release owner approves the opt-in soak. | — |
| `subtree_rules` | Rules engine delivery owner | Off by default. Scope, facts and reminders are testable on v0.1.17+5741. On a build containing #952, test those features and `rule set`, `rule withdraw` and `rule show` on an isolated installation with `TIGHTBEAM_SUBTREE_RULES=true`. With the flag enabled, organization rules that omit both audience filters apply to every session. | Remove after a successful opt-in soak of the complete feature or explicit release approval. | — |
| `TIGHTBEAM_ROW_REACTION_ASSIGN_WRITER` | State-driven rails delivery owner | Off by default. With `subtree_rules` enabled and an explicit assign reaction installed, set this to `true` at gateway startup to admit new assignment actions. A compatible build with this writer off still loads the definition, preserves and finishes already elected actions through the registered Recognition handler, and serves ordinary commands. Publish that complete reader before enabling the writer; a pre-assign build is outside the rollback window after assign definitions or actions exist. | Remove after the assignment action passes opt-in soak and release approval. | — |
| `TIGHTBEAM_WORK_ITEM_STATE_CAPTURE` | State-driven rails delivery owner | Off by default. At startup, installs connection-local TEMP capture for managed work item inserts and updates, and managed updates to `assignment.state`. The same managed DB transaction drains captured old/new state into the existing row-reaction store. Ordinary disposition observations keep their source identity; undeclared writes use the distinct `work_item_state_change` event kind and retain available principal and request attribution. Inserts use the separate `work_item_state_created` selector, with the actual insertion image and the final committed snapshot. Canonical assignment close and reopen keep their existing occurrence. Other captured assignment state changes use the explicit `assignment_state_change` selector. Assignment creation and deletion are outside this capture. This slice covers managed `DB.transaction` writes, including callers outside WorkItems. Autocommit `DB.query` and `DB.execute` writes, unmanaged connections, deletes and direct SQL batches are outside this slice and do not stage an event. A writer may be enabled only after a published compatible reader loads all captured event kinds, their rules, retained actions and any assignment pointer through recovery and rollback. | Remove after source-capture coverage and opt-in soak are approved. | — |
| `provider_accounts_enabled` | Provider accounts and capacity delivery owner | Off by default. Set `TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED=true` or `1` at startup to enable account schema, shared-login backfill, and writer custody. The capacity reader and its REST and Firehose paths can be tested on an isolated gateway containing #931. The complete account-switching and capacity workflows are pending. Settle writer leases with owning-host confirmation before opting out. Before opting out with a managed native Claude home, replace it through canonical shared credential onboarding while accounts are enabled. Startup with the flag off refuses an unsettled lease or a committed managed native home and preserves previously created account storage. | Complete account and capacity workflows pass soak, or explicit release approval. Keep the account-switching product setting. | — |
| `TIGHTBEAM_PEOPLE_MESSAGING` | Cross-system messaging delivery owner | Off by default. Testable on a build containing #974 and #1015 with gateway environment `TIGHTBEAM_PEOPLE_MESSAGING=true`, a separately authorized relay identity and a configured relay process. | Successful opt-in soak or explicit release approval. Keep relay authorization. | — |
| `harklight_pending_open_enabled` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED=true` and a compatible Agent/Server pair. The pre-0.2 first-open hold still applies. | Pending opens pass soak on the real Agent and Server pair, or explicit release approval. | — |
| HolderProd shipped default of `off` | HolderProd delivery owner | Testable in the first build containing #1021. Run `tightbeam config set holder-prod-mode sending` on the running gateway. The v0.1.17+5741 production scheduler is hard-coded off. | After successful opt-in soak or explicit release approval, remove the temporary shipped default of off. Keep the permanent operator controls. | — |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE` | Harklight gateway integration and Server release owners | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE=true` while the Server still exposes the migration field. Run capture with matching off. | Supported installs complete capture, and the transition passes soak or receives explicit release approval. Coordinate removal with retirement of the Server field. | — |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING=true` after capture reports zero remaining. Turn capture off before matching. | Opaque-ID-only routing passes soak after supported installs complete capture, or explicit release approval. | — |
| `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED` | Runtime | Default off, and stays off by default because it is a new feature (the item-wait commands), not an efficiency or correctness fix. Testable in an isolated build containing #911 with `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED=true` at gateway startup. No installed candidate yet. | Item waits pass opt-in soak or receive explicit release approval. | — |
| `TIGHTBEAM_WAIT_LINKS_ENABLED` | Runtime | Default off, and stays off by default because it is a new feature (wait reasons, wait-chain reads and waiting/running fields), not an efficiency or correctness fix. Testable in an isolated build containing #920 with `TIGHTBEAM_WAIT_LINKS_ENABLED=true` at gateway startup. Enable `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED=true` separately for item waits. No installed candidate yet. | Wait-chain behavior passes opt-in soak or receives explicit release approval. | — |
| `TIGHTBEAM_REGISTRY_ROUTES` | Tightbeam harness lead | Off by default. Set `TIGHTBEAM_REGISTRY_ROUTES=true` at gateway startup on an isolated installation; any value other than `true` or `false` refuses startup. With it on, spawn, harness switch, model change, host move, queued harness changes and Main and Tour Guide seeding record the catalog entry's credential provider and refuse `invalid_provider` when it does not belong to the selected harness. Test a Pi spawn onto a local endpoint model (`<name>/<model>`, recorded as `local_openai`), an explicit `--harness` with archetype model preferences, and a host move of an existing Pi local-endpoint session, which is refused while it still records `opencode_go`. With it off, every write path behaves as before. | Writer-side route validation passes opt-in soak, including a plan for sessions that still record a legacy Pi provider, or explicit release approval. | — |
| `TIGHTBEAM_WORK_ITEM_INDICATORS_ENABLED` | Gateway reads | Default off. Set `TIGHTBEAM_WORK_ITEM_INDICATORS_ENABLED=true` at gateway startup to enable [work-item indicators](work-item-indicators.md). Set `TIGHTBEAM_WAIT_LINKS_ENABLED=true` separately for waiting, running, waits and questions. | Turn on by default once Chat's work-item pills use it in a release, then remove the flag. | — |
| `TIGHTBEAM_ANTIGRAVITY_INTERACTIVE` | Antigravity harness delivery owner | Off by default, and stays off by default because it is a new feature that downloads a third-party binary. Turns the Antigravity harness on or off. When on, Antigravity sessions run every turn, including human Chat turns and agent-started turns such as wakes and assignments. Supports verified Darwin ARM64 and Linux x86_64/ARM64 CLI builds. Opt in before setup, then run `tightbeam onboard antigravity` in a terminal on the execution host if you still need to sign in. Explicitly opting in during setup or running onboarding downloads the pinned official `agy` from `storage.googleapis.com` and verifies it before using its native sign-in in a private managed profile. A normal upgrade does not download Antigravity. Existing explicit configurations may keep both absolute paths, `TIGHTBEAM_ANTIGRAVITY_CLI` and `TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME`. Unset both in the service configuration, or pass both as empty values on the next setup, to use the managed paths and sign in there. Satellite execution uses the configured SSH route and requires Python 3. Requires the registry route-identifier migration. The managed profile uses Tightbeam Rails and the shared ACP approval handler with the native terminal sandbox disabled. | The harness passes opt-in soak or receives explicit release approval. Keep the turn-origin record and Rails requirements. | — |

| `TIGHTBEAM_WORK_ITEM_FOLLOWTHROUGH_ENABLED` | Work coordination | Default off. Requires `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED=true`. An isolated build containing #983 observes successful owner turns carrying the saved slate reminder and reuses its pending reminder. Supervising-exec routing requires an explicit unique `work-item-followthrough-supervision` policy relation; none ships by default. No schema migration. | Item-wait integration and isolated recovery checks pass, followed by successful opt-in soak or explicit release approval. | — |

## Internal rollout and safety switches

| Switch | Owner | Testable | Removal condition | E2e areas |
| --- | --- | --- | --- | --- |
| `TIGHTBEAM_PI_TYPED_TURN_FAILURES` | Gateway Runtime | Default off. It is a correctness fix, but it stays off by default until it has live proof: no Pi turn has run on a live installation yet. Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_PI_TYPED_TURN_FAILURES=1`. Enables typed failures without replay. | Soak verifies failure reporting and recovered retries, upstream supplies equivalent behavior, or explicit release approval. | — |
| `harklight_focus_optin` | Harklight focus work item wi_2a8465d4 | On by default. Set `TIGHTBEAM_HARKLIGHT_FOCUS_OPTIN=false` in the gateway environment to turn it off. Conversation listeners then ignore focus frames, and agents read focus with `tightbeam harklight-focus` or subscribe for 30 minutes with `tightbeam harklight-focus-subscribe`. Creates the `harklight_focus_subscriptions` table only while on. | Removal after soak on the operator's install. | — |
| `harklight_postclose_chat_clause` | Harklight post-close chat work item wi_79f60c11 | On by default. Set `TIGHTBEAM_HARKLIGHT_POSTCLOSE_CHAT_CLAUSE=false` in the gateway environment to turn it off. A person's chat that the Harklight Server marks with `chat_window` (sent after its message closed) then reaches the agent with a clause saying so, how many minutes remain before chat closes (from `closes_at_ms`, when the agent receives it), and to send a new Harklight message to continue after that. No storage effect. Needs Harklight Server 0.2.45 or later, which marks the chat. | Removal after soak on the operator's install. | — |
| `harklight_shared_feed` | Harklight listener work item wi_bf045a95 | Off by default. Testable once merged, on an isolated installation, with gateway environment `TIGHTBEAM_HARKLIGHT_SHARED_FEED=true`, Harklight Agent 0.2.22 or newer and Harklight Server 0.2.49 or newer. The gateway then follows one Harklight stream per account (`listen --follow --all-sessions`) and routes each row to its conversation in-process; no per-conversation listener process is started. The stream declares the sender IDs its conversations were started under (`--owner`, on the listen and on every pending read), so the Server marks delivered only those conversations; a conversation another system started on the same account is heard, passed over and left waiting for that system's own reader. A sender ID this gateway uses must be used by nothing else on the Harklight account, and a reader that declares nothing must not read Tightbeam's connection: it marks delivered what it reads, and that is then missing from the stream's pending reads. The stream's position is the account's and belongs to its declaration: the first start, a position the Server no longer serves, and a conversation started under a sender ID not yet declared each read what is waiting once. Adds the `harklight_account_feeds` and `harklight_account_feed_kept` tables; the second holds an answer or Chat whose send has not settled or whose conversation's session is unavailable, until it can be delivered. Turning the flag off again returns to per-conversation listeners, which continue from each conversation's own saved position; the stream does not move it, so they read again what the stream delivered and deliver none of it twice. A conversation on the stream is finished at the time the Server gives for closing Chat on its last message (Harklight Server 0.2.47 or newer); a message the Server gave no time for counts fifteen minutes from its end, as with the per-conversation listeners. Chat the Server accepted after that is still delivered, to the conversation's followers as well, who stay its followers when it is finished. Rows kept for a conversation whose session is retired with no follower are dropped, and logged, when that time passes. While the stream is stopped, each of its conversations is in an outage as it would be with a listener of its own: its session gets the same notice when the stream has stayed stopped for ten minutes and the same notice when it is back, and a conversation in an outage is not finished until then. A stream that dies instead of stopping is treated the same way. The owner's Main gets the reports the per-conversation listeners send it: an installed Agent version this release was not verified with, and a stop or a refused reconnect that shows an incompatibility, once for the stream and naming the connection's earliest open conversation. | Removal, together with the per-conversation listener and its fifteen-minute stopgap, after owner-only delivery is in and the operator's install has soaked. | — |
| `TIGHTBEAM_DIAGNOSTIC_EXPIRY` | Retention owner | Default off, and stays off by default because it deletes data and no production expiry policy is approved. Testable on v0.1.17+5741 only in isolated data under the current approval, with gateway environment `TIGHTBEAM_DIAGNOSTIC_EXPIRY=true`. Deletes eligible 30-day diagnostics. | Production expiry policy is approved and soak verifies the writer budget, or explicit release approval. | — |
| `TIGHTBEAM_FOLLOW_UP_DATA_ROWS` | Follow-up-as-data refactor delivery owner | Off by default, and stays off by default because turning it on raises the rollback floor. Set `TIGHTBEAM_FOLLOW_UP_DATA_ROWS=true` at gateway startup on an isolated installation. With it on, converted follow-ups (filing remedies first) are stored as kind-and-facts data rows that a later build replays; with it off they are stored as closure rows exactly as before. Builds with this change carry out pending rows of both formats whatever the setting. A build that has the data reader but not a converted kind's handler keeps that kind's rows parked, warning hourly, and does not run them; a build without the reader flags them. Enable it only where the release you would roll back to has the reader and the handler for every converted kind. | Every planned conversion is merged and a published release carrying the reader and the converted kinds is the running build, then the delivery owner's flag process. | — |
| `TIGHTBEAM_COMPACT_WAKE_WRITES` | Wake storage delivery owner | Off by default. Setting it to `true` at startup on an isolated installation links ordinary prompt retry payloads, stores eligible ordinary timer, fact and item-wait triggers in companion rows, and writes new recurring cron roots into `cron_wake_jobs` with the no-deadline sentinel on `wakes`. With it off, new payloads, triggers and recurring schedules write inline. Existing compact rows remain deliverable in either mode. Live activation requires operator approval, a serving published release carrying all three bridges (`v0.1.17+7322` or later), packaged rollback qualification, passing writer-held timing checks for mixed eager recognition and ready-source selection, and cron due and claim qualification at the measured pending count with 20,000 pending as the stress case. Once any compact row exists, `v0.1.17+7322` (the first published release carrying all three bridges) is the in-place rollback floor with this switch off. Going further back requires snapshot restore and reconciliation. | After all wake storage slices soak, live inline work is converted and the operator approves lifting the switch. | — |
| `TIGHTBEAM_TEST_PROVIDER_BASE_URLS` | deliverator:e2e-harness | Test only; unset by default and never set in production. Set at gateway startup, and in the environment of `tightbeam onboard`, to comma-separated `provider=base-url` pairs such as `anthropic=http://127.0.0.1:18080,openai=http://127.0.0.1:18080,gemini=http://127.0.0.1:18080`. `anthropic` replaces `https://api.anthropic.com` and `openai` replaces `https://api.openai.com` and `https://chatgpt.com` in Tightbeam's own provider calls: model lists, credential liveness and profile checks, onboarding finish, CLI onboarding key validation and capacity probes. Every harness process gets `ANTHROPIC_BASE_URL` from the `anthropic` base; Codex's own model traffic follows the `config.toml` the test writes. `GET /version` lists `test-provider-base-urls-v1` in builds that support the setting. Any other value refuses startup. `gemini` gives Antigravity `GOOGLE_GEMINI_BASE_URL` and a placeholder `GEMINI_API_KEY`, and Tightbeam then signs Antigravity in with its API-key method instead of Google sign-in. Cursor is not covered; Pi already reaches a local endpoint through `tightbeam onboard local-openai`. | Stays while end-to-end runs use a fake model server. | — |
| `rail_sweep_cleanup` | Retention owner | Not ready for rollout testing. v0.1.17+5741 contains an isolated-test path using `config :tightbeam, :rail_sweep_cleanup, true`. A bounded, resumable cleanup is pending. | Accepted cleanup passes soak, or explicit release approval. | — |
| `TIGHTBEAM_HARNESS_VERSION_SEEN` | Gateway / known-models discovery owner | Off by default. Source-only implementation; current-main verification and isolated rollout are pending. Set `TIGHTBEAM_HARNESS_VERSION_SEEN=true` at gateway startup to record the first successfully initialized Claude or Codex engine version, with its first host. Unknown selection and failed initialization emit no fact. | Discovery consumer is wired to the fact and the event-driven trigger is accepted, followed by the normal flag release process. | — |

## Removed flags

| Flag | Outcome |
| --- | --- |
| `TIGHTBEAM_FIRST_RUN_ONBOARDING` | Removed with the first-run onboarding release. Fresh installations open a Tour Guide welcome. Upgrading an existing installation leaves its sessions and identity in place. |
| `harklight_grouped_outage_notices_enabled` | Removed after soak approval. Nearby listener outages and recoveries are grouped by receiver and pending recoveries persist in `harklight_outage_recoveries`. |

## Product settings

| Setting | Purpose |
| --- | --- |
| `holder-prod-mode` | Default `off`. Choose `sending`, `report-only`, or `off`. Boot override `TIGHTBEAM_HOLDER_PROD_MODE`. |
| `holder-prod-hourly-cap` | Default `16` per rolling hour. Boot override `TIGHTBEAM_HOLDER_PROD_HOURLY_CAP`. |
| `holder-prod-quiet-minutes` | Default `30` minutes of holder inactivity. Boot override `TIGHTBEAM_HOLDER_PROD_QUIET_MINUTES`. |
| `holder-prod-scan-interval-seconds` | Default `60` seconds between scans while sending or reporting. Boot override `TIGHTBEAM_HOLDER_PROD_SCAN_INTERVAL_SECONDS`. |
| `holder-prod-per-scan-cap` | Default `16` admissions per scan. Deliverable pending prods reserve room in this cap and the hourly budget. Boot override `TIGHTBEAM_HOLDER_PROD_PER_SCAN_CAP`. |
| Automatic account switching on/off | Planned operator control for account selection after exhaustion. The account delivery work owns the setting name. |
| `TIGHTBEAM_COORDINATOR_HOLD_DECISIONS` | Controls the coordinator hold decision worker. Defaults to on and accepts explicit `false`. |
| `TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION` | Authorizes one authenticated session to relay people-message operations. Unset until configured. |
| `TIGHTBEAM_DECISION_RELAY_PROCESSES` | Comma-separated process names allowed to pass on an owner's exact choice for a coordinator-hold decision request with `operator-rule --as-process`. Empty by default. Enabling the bundled decision-request relay allows `decision-request-relay` only. |

Use `tightbeam config get <setting>` to read the effective HolderProd value and its source.
`tightbeam config set <setting> <value>` applies the change to the running gateway and
persists it across restarts. Persisted values override boot environment values. When
`TIGHTBEAM_HOLDER_PROD_MODE` is unset, the legacy `TIGHTBEAM_HOLDER_PROD_REPORT_ONLY=true`
still selects `report-only` unless the mode is persisted. Lowering the per-scan cap
limits new admissions while pending prods drain.

The item-wait table is additive upgrade schema and is created even while its flag
is off. Disabled commands refuse without writing rows; reads omit the wait field
and reminder logic does not consult item waits. Enabling the flag requires an
operator configuration change.

The work-item indicators route answers exactly like an unknown route while off.
Its waiting, running, waits and questions fields also require wait links.

### Work-item filing and edit selector

Use `events = ["work_item_filed_or_modified"]` in an explicitly configured
row-reaction rail. The selector matches ordinary filings, successful
`work-item-update` edits, and lifecycle changes across work items under the
rule's existing scope. A handoff of an existing item or session custody
transfer also matches when it changes the item's delivery owner. An ordinary
edit reports the changed field names in `event.changedFields`. The event carries no body text. No-op or refused
writes do not match. A request combining body and metadata remains invalid.

Canonical filings and lifecycle writes keep their existing occurrence IDs.
With managed state capture already enabled, unmatched captured inserts and
state changes also match. A captured insert linked to a canonical filing
continues to match the old explicit insert selector, while the umbrella
matches the canonical filing. Listing the umbrella and the canonical event
kind in one rule evaluates the rule once for that occurrence.

With the capture flag on, only operations matched by a loaded occurrence
selector stage a change. Generic capture retains an event only when a rule elects an effect or
the existing action store records work for retry or review. Captured changes
that elect nothing do not add durable event or action rows. Canonical
observations and previously retained capture records keep their identities
and recovery behavior.

The selector requires a reader that understands it and the edit observation
before it is configured. It does not grant write access, install a rail,
enable a writer, or extend an existing live state-capture soak.

A maintenance caller can select an unreferenced generic capture by
organization and event ID for removal. An action, including an accepted
notice with an undelivered wake, keeps its event. A pending Recognition
reference or unreadable pointer also prevents removal. There is no
automatic retention schedule.

### Current-state Rails selectors

Use `work_item_current_state` or `assignment_current_state` for a rule
whose eligibility depends on the current record. These selectors recheck
after committed changes and at startup. A rail that lists a current-state
selector elects only for the listed current-state subjects. Use a separate
occurrence rail for recurring effects such as an effect on every reopen.

One organization, family, subject kind and ID, and effect slot identify an
action. A subject that has never qualified can elect on its first eligible
check. A settled or withdrawn slot keeps its receipt if the same subject
qualifies again. A scheduled notice still goes through normal delivery and
withdrawal checks. Use a reader that supports the selector and its action
recovery before configuring current-state rails.
