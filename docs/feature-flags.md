# Feature-flag register

A flagged feature can be enabled on a designated installation for testing.
Shipping builds keep their opt-in gate during testing and soak. A feature is
released when the temporary flag and its obsolete off-path are removed after
a successful soak or explicit release approval from the product owner.

## Requested features behind a flag

| Flag | Owner | Testable | Removal condition |
| --- | --- | --- | --- |
| `harness_switch_context_enabled` | Harness-switch delivery owner | Enabled by default since v0.1.17+5741. Builds with the runtime setting accept `TIGHTBEAM_HARNESS_SWITCH_CONTEXT_ENABLED=false` in the gateway startup environment to opt out of new portable handoffs. | Remove after accepted real-provider A2 soak verifies visible history, portable context, destination fit and once-only pending delivery. |
| `subtree_rules` | Rules engine delivery owner | Scope, facts and reminders are testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_SUBTREE_RULES=true`. The complete feature awaits saved rule commands. | Complete feature passes soak, or explicit release approval. |
| `provider_accounts_enabled` | Provider accounts and capacity delivery owner | Off by default. Set `TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED=true` or `1` at startup to enable account schema, shared-login backfill, and writer custody. The complete account-switching and capacity workflows are pending. Settle writer leases with owning-host confirmation before opting out. Startup with the flag off refuses an unsettled lease and preserves previously created account storage. | Complete account and capacity workflows pass soak, or explicit release approval. Keep the account-switching product setting. |
| `TIGHTBEAM_PEOPLE_MESSAGING` | Cross-system messaging delivery owner | Off by default. Testable on a build containing #974 and #1015 with gateway environment `TIGHTBEAM_PEOPLE_MESSAGING=true`, a separately authorized relay identity and a configured relay process. | Successful opt-in soak or explicit release approval. Keep relay authorization. |
| `harklight_pending_open_enabled` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED=true` and a compatible Agent/Server pair. The pre-0.2 first-open hold still applies. | Pending opens pass soak on the real Agent and Server pair, or explicit release approval. |
| HolderProd shipped default of `off` | HolderProd delivery owner | Testable in the first build containing #1021. Run `tightbeam config set holder-prod-mode sending` on the running gateway. The v0.1.17+5741 production scheduler is hard-coded off. | After successful opt-in soak or explicit release approval, remove the temporary shipped default of off. Keep the permanent operator controls. |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE` | Harklight gateway integration and Server release owners | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE=true` while the Server still exposes the migration field. Run capture with matching off. | Supported installs complete capture, and the transition passes soak or receives explicit release approval. Coordinate removal with retirement of the Server field. |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING=true` after capture reports zero remaining. Turn capture off before matching. | Opaque-ID-only routing passes soak after supported installs complete capture, or explicit release approval. |
| `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED` | Runtime | Default off. Testable in an isolated build containing #911 with `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED=true` at gateway startup. No installed candidate yet. | Item waits pass opt-in soak or receive explicit release approval. |
| `TIGHTBEAM_WAIT_LINKS_ENABLED` | Runtime | Default off. Testable in an isolated build containing #920 with `TIGHTBEAM_WAIT_LINKS_ENABLED=true` at gateway startup. Enable `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED=true` separately for item waits. No installed candidate yet. | Wait-chain behavior passes opt-in soak or receives explicit release approval. |
| `TIGHTBEAM_WORK_ITEM_INDICATORS_ENABLED` | Gateway reads | Default off. Set `TIGHTBEAM_WORK_ITEM_INDICATORS_ENABLED=true` at gateway startup to enable [work-item indicators](work-item-indicators.md). Set `TIGHTBEAM_WAIT_LINKS_ENABLED=true` separately for waiting, running, waits and questions. | Turn on by default once Chat's work-item pills use it in a release, then remove the flag. |
| `TIGHTBEAM_ANTIGRAVITY_INTERACTIVE` | Antigravity harness delivery owner | Off by default. Local Darwin ARM64 only, with the pinned native CLI path in `TIGHTBEAM_ANTIGRAVITY_CLI` and a dedicated signed-in `TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME`. Requires the registry route-identifier migration. The managed profile uses Tightbeam Rails and the shared ACP approval handler with the native terminal sandbox disabled. | Supported interactive flows pass opt-in soak or receive explicit release approval. Keep the interactive origin and Rails requirements. |

## Internal rollout and safety switches

| Switch | Owner | Testable | Removal condition |
| --- | --- | --- | --- |
| `TIGHTBEAM_PI_TYPED_TURN_FAILURES` | Gateway Runtime | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_PI_TYPED_TURN_FAILURES=1`. Enables typed failures without replay. | Soak verifies failure reporting and recovered retries, upstream supplies equivalent behavior, or explicit release approval. |
| `harklight_grouped_outage_notices_enabled` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_GROUPED_OUTAGE_NOTICES_ENABLED=true`. Stages notification grouping and durable recovery storage. | Grouped outage handling passes soak on the real pair, or explicit release approval. |
| `TIGHTBEAM_DIAGNOSTIC_EXPIRY` | Retention owner | Testable on v0.1.17+5741 only in isolated data under the current approval, with gateway environment `TIGHTBEAM_DIAGNOSTIC_EXPIRY=true`. Deletes eligible 30-day diagnostics. | Production expiry policy is approved and soak verifies the writer budget, or explicit release approval. |
| `rail_sweep_cleanup` | Retention owner | Not ready for rollout testing. v0.1.17+5741 contains an isolated-test path using `config :tightbeam, :rail_sweep_cleanup, true`. A bounded, resumable cleanup is pending. | Accepted cleanup passes soak, or explicit release approval. |

## Removed flags

| Flag | Outcome |
| --- | --- |
| `TIGHTBEAM_FIRST_RUN_ONBOARDING` | Removed with the first-run onboarding release. Fresh installations open a Tour Guide welcome. Upgrading an existing installation leaves its sessions and identity in place. |

## Product settings

| Setting | Purpose |
| --- | --- |
| `holder-prod-mode` | Persistently choose sending, report-only, or off without restarting the gateway. |
| `holder-prod-hourly-cap` | Persistently set the rolling hourly cap without restarting the gateway. |
| `holder-prod-quiet-minutes` | Persistently set the quiet interval in minutes without restarting the gateway. |
| Automatic account switching on/off | Planned operator control for account selection after exhaustion. The account delivery work owns the setting name. |
| `TIGHTBEAM_COORDINATOR_HOLD_DECISIONS` | Controls the coordinator hold decision worker. Defaults to on and accepts explicit `false`. |
| `TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION` | Authorizes one authenticated session to relay people-message operations. Unset until configured. |

The item-wait table is additive upgrade schema and is created even while its flag
is off. Disabled commands refuse without writing rows; reads omit the wait field
and reminder logic does not consult item waits. Enabling the flag requires an
operator configuration change.

The work-item indicators route answers exactly like an unknown route while off.
Its waiting, running, waits and questions fields also require wait links.
