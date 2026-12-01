# Feature-flag register

This register records the default-off flags used to land large features on
`main`. The branch and release policy lives in [AGENTS.md](../AGENTS.md).

For each feature flag, name the actual configuration control, describe the
behavior it enables, and record its default, accountable owner and removal
condition. Use a public team or responsibility name for ownership rather than a
private user identifier. The removal condition should say when the feature can
become normal behavior or be removed.

This register is not an inventory of every existing configuration option.

| Flag / configuration control | Enabled behavior | Default | Owner | Removal condition |
| --- | --- | --- | --- | --- |
| `TIGHTBEAM_PI_TYPED_TURN_FAILURES=1` | Reports exhausted Pi retries and final Pi turn errors through the gateway's failed-turn route and suppresses automatic replay of those typed failures. | Off | Gateway | Remove after a release soak verifies failure reporting and recovered retries, or after upstream supplies equivalent failure reporting. |
| `harness_switch_context_enabled` | Captures bounded source context at a harness switch and binds a fitting historical section to the first destination prompt. | `true` | Gateway | Remove after real release-soak acceptance confirms portable context and destination fit across supported harnesses. |
| `subtree_rules` (`config :tightbeam, :subtree_rules`; `TIGHTBEAM_SUBTREE_RULES`; read with `Tightbeam.FeatureFlags.subtree_rules?/0`) | Subtree rules: `scope = { subtree_of = "role:<name>" }` and the `roles` filter on statutes, policies and reactions, the `anchor` notice target, every-session default for org rules, and the facts, `contains` operator and `[[reminder]]` form built on them. | `false` | Rules engine | Remove once subtree rules have passed a release soak and the org has adopted them as normal behavior. |
| `TIGHTBEAM_PEOPLE_MESSAGING` | Enables neutral people-message commands, storage and conversation routing. Set to `true` at gateway boot to opt in. Disabled boots leave existing people-message tables untouched and do not create them. | `false` | Gateway | Remove when people messaging is ready for default activation. |
| `TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION` | When people messaging is enabled, grants one authenticated session permission to collect and report queued people-message operations and submit inbound events. Queued operations remain undelivered until a configured relay reports them. | Unset | Gateway | Keep the explicit relay permission while an independent relay can serve the organization. |
| `harklight_pending_open_enabled` (`TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED` at gateway startup) | Enables pending reads for first opens and expired checkpoints, plus their durable open state. | `false` | Gateway | Remove after soak acceptance on the real Agent/Server pair. |
| `harklight_grouped_outage_notices_enabled` (`TIGHTBEAM_HARKLIGHT_GROUPED_OUTAGE_NOTICES_ENABLED` at gateway startup) | Groups nearby listener outages by recipient and persists recoveries for grouped delivery. | `false` | Gateway | Remove after soak acceptance on the real Agent/Server pair. |
| `TIGHTBEAM_FIRST_RUN_ONBOARDING=true` | Enables the once-per-installation Chat welcome when setup invokes `tightbeam onboard --first-run`. | `false` | Installer owner | Keep setup opt-in until prompt approval and first-run acceptance on supported installers, then remove with the installer default change. |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING=true` | Uses captured opaque Harklight item IDs for pre-0.2 routing and changes. Enable after capture reports zero remaining. | `false` | Gateway release owner | Remove after supported installations have recorded their retained item IDs and the release soak confirms item-ID-only routing and changes. |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE=true` | Captures opaque IDs for pre-0.2 sends using a read that does not mark delivery. Can run with routing disabled. The gateway logs `Harklight item ID capture remaining=0` when complete. | `false` | Gateway release owner | Remove with the transitional Server field after supported installations finish capture. |
| `provider_accounts_enabled` | Creates the provider-account schema and enables shared-login backfill at gateway startup. | `false` | Gateway | Remove after provider-account lifecycle and upgrade acceptance. |
| `work_item_waits_enabled` (`TIGHTBEAM_WORK_ITEM_WAITS_ENABLED=true`) | Records explicit item waits and quiets only their routing/slate reminders. | `false` | Work-item coordination | Remove after explicit rollout approval and release-soak acceptance. |
| `TIGHTBEAM_DIAGNOSTIC_EXPIRY=true` | Expires rule effect, rule notice and rail episode writer diagnostics after 30 days in paced SQLite batches. | `false` | Gateway | Keep opt-in until the expiry policy is approved for default operation and isolated and release-soak measurements confirm acceptable writer latency. |

## Requested features behind a flag

| Flag | Owner | Testable | Removal condition |
| --- | --- | --- | --- |
| HolderProd shipped default of `off` | HolderProd delivery owner | From the first build containing PR #1021, an admin can run `tightbeam config set holder-prod-mode sending` on a running Gateway. | Release after a successful soak or explicit release approval from the product owner. Remove the temporary opt-in default so sending is available to everyone by default. Keep the permanent operator controls. |

## Product settings

| Setting | Purpose |
| --- | --- |
| `holder-prod-mode` | Persistently choose sending, report-only, or off without restarting the Gateway. |
| `holder-prod-hourly-cap` | Persistently set the rolling hourly cap without restarting the Gateway. |
| `holder-prod-quiet-minutes` | Persistently set the quiet interval in minutes without restarting the Gateway. |


The item-wait table is additive upgrade schema and is created even while the flag is off. Disabled commands refuse without writing rows; reads omit the wait field and reminder logic does not consult item waits. Enabling the flag requires an operator configuration change.
