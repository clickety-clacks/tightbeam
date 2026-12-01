# Feature-flag register

A feature stays behind a flag even when the flag defaults to on. The feature
is released when a published version removes its temporary flag and obsolete
off-path. Replace planned release descriptions with exact tags as they are
published. Removal owners carry the change after the default-on soak succeeds.

## Requested features behind a flag

| Flag | Behavior and default | Default-on release | Flag removal release | Removal owner |
| --- | --- | --- | --- | --- |
| `harness_switch_context_enabled` | Carries bounded working context across harness switches. On. | v0.1.17+5741 | First release after real-provider soak confirms context carryover and destination fit. | Harness-switch delivery owner |
| `subtree_rules` / `TIGHTBEAM_SUBTREE_RULES` | Enables role-scoped rules, facts, reminders and saved rule commands. Off. | Release completing saved rule commands and upgrade acceptance. | First release after successful subtree-rule soak. | Rules engine delivery owner |
| `provider_accounts_enabled` | Enables provider-account schema and shared-login backfill. Off. | Release completing the account lifecycle, switching, capacity access and upgrade acceptance. | First release after successful account and capacity soak. Keep the account-switching product setting. | Provider accounts and capacity delivery owner |
| `TIGHTBEAM_PEOPLE_MESSAGING` | Enables neutral messaging, storage and conversation routing. Off. | Release completing named and group workflow acceptance. | First release after successful default-on messaging soak. Keep explicit relay authorization. | Cross-system messaging delivery owner |
| `harklight_pending_open_enabled` / `TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED` | Enables pending reads for first opens and expired checkpoints. On with this change. Set the environment switch to `false` to disable it. | Next release containing this change, after v0.1.17+5741. | First release after successful soak on the real Agent and Server pair. | Harklight gateway integration owner |
| `TIGHTBEAM_FIRST_RUN_ONBOARDING` | Enables the one-time Chat welcome during setup. Off. | Release with approved welcome wording and first-run acceptance on supported installers. | First release after successful default-on installer soak. | Installer onboarding delivery owner |
| `holder_prod` | Legacy startup gate for sending prods on stalled work. Off before the scheduler change. | Pending the release containing the live-configurable scheduler change. | Same release replaces the hard-coded gate with persisted operator settings. The owner verifies that transition during soak and the initial observation period. | HolderProd delivery owner |
| `TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING` and `TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE` | Temporary migration switches for opaque routing IDs. Both off. Capture is markless and runs while the Server supplies the migration field. | Per-install cutover. Run capture while the field is available. Switch to matching after the capture log reports zero remaining. No fleet-wide default-on tag is planned. | First release after supported installs complete capture and the soak confirms opaque-ID routing without legacy selectors. Coordinate capture removal with removal of the Server field. | Harklight gateway integration and Server release owners |

## Internal rollout and safety switches

| Switch | Default | Purpose |
| --- | --- | --- |
| `TIGHTBEAM_PI_TYPED_TURN_FAILURES` | Off. Set to `1` to opt in. | Lets the gateway report typed failures from the pinned Pi adapter without replaying failed turns. |
| `harklight_grouped_outage_notices_enabled` / `TIGHTBEAM_HARKLIGHT_GROUPED_OUTAGE_NOTICES_ENABLED` | Off | Stages notification grouping and durable recovery storage. |
| `TIGHTBEAM_DIAGNOSTIC_EXPIRY` | Off | Allows explicitly approved testing of 30-day diagnostic expiry in paced batches. |
| `rail_sweep_cleanup` | Off | Holds back one-time historical sweep cleanup until it can run within a bounded writer budget and resume. |

## Product settings

| Setting | Purpose |
| --- | --- |
| `holder-prod-mode`, `holder-prod-hourly-cap`, `holder-prod-quiet-minutes` | Persisted operator controls in the pending HolderProd scheduler change. Choose sending, report-only or off, set the rolling hourly cap, and set the quiet interval. |
| Automatic account switching on/off | Planned operator control for account selection after exhaustion. The account delivery work owns the setting name. |
| `TIGHTBEAM_COORDINATOR_HOLD_DECISIONS` | Controls the coordinator hold decision worker. Defaults to on and accepts explicit `false`. |
| `TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION` | Authorizes one authenticated session to relay people-message operations. Unset until configured. |
