# Feature-flag register

A flagged feature can be enabled on a designated installation for testing.
Shipping builds keep their opt-in gate during testing and soak. A feature is
released when the temporary flag and its obsolete off-path are removed after
a successful soak or explicit release approval from the product owner.

## Requested features behind a flag

| Flag | Owner | Testable | Removal condition |
| --- | --- | --- | --- |
| `harness_switch_context_enabled` | Harness-switch delivery owner | Testable on v0.1.17+5741. Packaged application setting `config :tightbeam, :harness_switch_context_enabled, true` is already effective by default. | Real-provider soak confirms context carryover and destination fit, or explicit release approval. |
| `subtree_rules` | Rules engine delivery owner | Scope, facts and reminders are testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_SUBTREE_RULES=true`. The complete feature awaits saved rule commands. | Complete feature passes soak, or explicit release approval. |
| `provider_accounts_enabled` | Provider accounts and capacity delivery owner | Account schema and shared-login backfill are testable on v0.1.17+5741 in an isolated checkout with `config :tightbeam, :provider_accounts_enabled, true`. The complete account-switching and capacity workflows are pending. | Complete account and capacity workflows pass soak, or explicit release approval. Keep the account-switching product setting. |
| `TIGHTBEAM_PEOPLE_MESSAGING` | Cross-system messaging delivery owner | Off by default. Testable on a build containing #974 and #1015 with gateway environment `TIGHTBEAM_PEOPLE_MESSAGING=true`, a separately authorized relay identity and a configured relay process. | Successful opt-in soak or explicit release approval. Keep relay authorization. |
| `harklight_pending_open_enabled` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED=true` and a compatible Agent/Server pair. The pre-0.2 first-open hold still applies. | Pending opens pass soak on the real Agent and Server pair, or explicit release approval. |
| `TIGHTBEAM_FIRST_RUN_ONBOARDING` | Installer onboarding delivery owner | Testable on a fresh isolated installation using v0.1.17+5741 with `TIGHTBEAM_FIRST_RUN_ONBOARDING=true` in the installer environment. Welcome wording approval and supported-installer acceptance are pending. | Approved welcome and setup flow pass soak, or explicit release approval. |
| `holder_prod` | HolderProd delivery owner | The new scheduler is testable once a release contains PR #1021. Off by default in that build. An admin can run `tightbeam config set holder-prod-mode sending`. The v0.1.17+5741 production scheduler gate is hard-coded off. | PR #1021 replaces the hard-coded gate with persisted product settings. Verify the transition during soak and the initial observation period. |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE` | Harklight gateway integration and Server release owners | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE=true` while the Server still exposes the migration field. Run capture with matching off. | Supported installs complete capture, and the transition passes soak or receives explicit release approval. Coordinate removal with retirement of the Server field. |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING=true` after capture reports zero remaining. Turn capture off before matching. | Opaque-ID-only routing passes soak after supported installs complete capture, or explicit release approval. |
| `TIGHTBEAM_WORK_ITEM_WAITS_ENABLED` | Runtime delivery owner | No candidate yet. Isolated build of #911 only. | Item waits pass opt-in soak or receive explicit release approval. |
| `TIGHTBEAM_WAIT_LINKS_ENABLED` | Runtime delivery owner | No candidate yet. Isolated build of #920 only. | Wait-chain behavior passes opt-in soak or receives explicit release approval. |

## Internal rollout and safety switches

| Switch | Owner | Testable | Removal condition |
| --- | --- | --- | --- |
| `TIGHTBEAM_PI_TYPED_TURN_FAILURES` | Gateway Runtime | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_PI_TYPED_TURN_FAILURES=1`. Enables typed failures without replay. | Soak verifies failure reporting and recovered retries, upstream supplies equivalent behavior, or explicit release approval. |
| `harklight_grouped_outage_notices_enabled` | Harklight gateway integration owner | Testable on v0.1.17+5741 with gateway environment `TIGHTBEAM_HARKLIGHT_GROUPED_OUTAGE_NOTICES_ENABLED=true`. Stages notification grouping and durable recovery storage. | Grouped outage handling passes soak on the real pair, or explicit release approval. |
| `TIGHTBEAM_DIAGNOSTIC_EXPIRY` | Retention owner | Testable on v0.1.17+5741 only in isolated data under the current approval, with gateway environment `TIGHTBEAM_DIAGNOSTIC_EXPIRY=true`. Deletes eligible 30-day diagnostics. | Production expiry policy is approved and soak verifies the writer budget, or explicit release approval. |
| `rail_sweep_cleanup` | Retention owner | Not ready for rollout testing. v0.1.17+5741 contains an isolated-test path using `config :tightbeam, :rail_sweep_cleanup, true`. A bounded, resumable cleanup is pending. | Accepted cleanup passes soak, or explicit release approval. |

## Product settings

| Setting | Purpose |
| --- | --- |
| `holder-prod-mode`, `holder-prod-hourly-cap`, `holder-prod-quiet-minutes` | Persisted operator controls in the pending HolderProd scheduler change. Choose sending, report-only or off, set the rolling hourly cap, and set the quiet interval. |
| Automatic account switching on/off | Planned operator control for account selection after exhaustion. The account delivery work owns the setting name. |
| `TIGHTBEAM_COORDINATOR_HOLD_DECISIONS` | Controls the coordinator hold decision worker. Defaults to on and accepts explicit `false`. |
| `TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION` | Authorizes one authenticated session to relay people-message operations. Unset until configured. |
