# Harness adapter seam coverage

Source of truth: `harness-adapter-seam-v1.md`, READY r10. Baseline:
`5ae730c8a32ca423b6107525a25fc438c605aa5d`.

This is the implementation checklist re-derived from this worktree before any
production edit. Line numbers describe the baseline and intentionally drift as
the sites move. A grouped row covers every named line in that group.

## Scan

The inventory was derived with:

```sh
rg -n -g '*.ex' -g '*.exs' \
  -e '(:claude|:codex|"claude"|"codex")' lib config
rg -n -g '*.ex' -g '*.exs' \
  -e 'CODEX_HOME|CLAUDE_CONFIG_DIR|codex-acp|claude-agent-acp|auth\.json|oauth-token|settings\.json|hooks\.json' \
  lib config
rg -n -g '*.ex' -g '*.exs' \
  -e 'case .*harness|if .*harness|unless .*harness|harness in|harness ==' lib config
rg -n -g '*.ex' -g '*.exs' \
  -e '\[:claude, :codex\]|\[:codex, :claude\]|\["claude", "codex"\]|\["codex", "claude"\]' \
  lib config
rg -n -e 'claude|codex|harness' cli/src/*.rs
```

The broad identity scan found 121 lines in 15 Elixir/config files. The
mechanics scan found 41 lines. The Rust scan found the three binding consumers
plus test oracles. SQL single-quoted enum values and the three gate-named
closed-world tests were inspected separately.

## Elixir production and config

| Baseline site | Coupling | Destination / carve-out | Required proof |
|---|---|---|---|
| `config/runtime.exs:15-24` | closed-world env parser | `Harness.parse!/1`; configured value feeds `Harness.default/0` | fixture selectable through runtime/default path; unknown raises |
| `lib/tightbeam/application.ex:31` | hard-coded application default | `Harness.default/0` (product config remains authoritative) | configured default and registry-first fallback |
| `lib/mix/tasks/tightbeam.catalog_diff.ex:9,111-119` | hard-coded catalog sweep | registry (`Harness.all/0`) | catalog diff covers every registered harness |
| `lib/mix/tasks/tightbeam.doctor.ex:10,32-34,63-85` | hard-coded sweep/default | registry plus `Harness.default/0` | doctor inventory is registry-driven |
| `lib/tightbeam/acp/adapter.ex:27-37,61` | home env, permission and effort descriptors | `session_config/2` and launch plan | new/load, strict effort, rollback, contained/uncontained parity |
| `lib/tightbeam/acp/adapter.ex:251-273,555-559` | NEW/LOAD `_meta` shapes | `session_config/2` | new, load, and gate-attestation parity |
| `lib/tightbeam/acp/adapter.ex:410-419` | Codex-private auth envelope | `classify_auth_event/1` | terminal/transient/unknown parity |
| `lib/tightbeam/archetypes.ex:20,699-706` | type and closed-world validation/message | registry plus `Harness.parse!/1` | registry-driven error remains specific and rejecting |
| `lib/tightbeam/codex_acp_patch.ex:53-126` | adapter versions, bundles, package layout, harness dispatch | private implementation used by `ensure_adapter/1`; generic patch primitive may remain substrate-owned | local absence refusal and local/remote patch parity |
| `lib/tightbeam/credentials.ex` | provider completion and exact harness-home install | credential-provider registry lookup plus `credential_path/3` | one regular credential file in the named machine's harness home |
| `lib/tightbeam/credentials.ex:441-448,464-467,507-567` | ceremony executables/env/staging filenames | named provider ceremony/store exemption | onboarding ceremonies unchanged |
| `lib/tightbeam/gateway.ex` | credential service startup | no credential boot harvest | boot does not import legacy credentials; provider reads still use the exact home |
| `lib/tightbeam/gateway.ex:287-290` | Codex-specific catalog option | `fetch_catalog/1` state owned by harness module | catalog startup parity |
| `lib/tightbeam/gateway.ex:353-361` | hard-coded CLI readiness sweep | registry plus `probe_cli/1` | all registered harnesses probed; at least one required |
| `lib/tightbeam/gateway.ex:808-817` | hard-coded org options and provider inference | registry; provider stamped on catalog entry | returned catalog/provider parity |
| `lib/tightbeam/gateway.ex:958-967` | default harness provider mapping | `Harness.default/0`; deferred default-session provider comes from the selected catalog entry | default session parity |
| `lib/tightbeam/gateway.ex:986-1004` | Codex shim construction | `probe_cli/1` / harness-owned launch mechanics | pinned CLI/shim behavior parity |
| `lib/tightbeam/gateway.ex:1158-1162` | hard-coded health inventory | registry | list response contains every registered harness |
| `lib/tightbeam/gateway.ex:1568-1572` | two-field guidance snapshot | registry map | served guidance covers every harness |
| `lib/tightbeam/gateway.ex:2243-2271` | spawn parse and provider mapping with default-to-Claude bug | `Harness.parse!/1`, `credential_provider/0`; later selected catalog entry is provider authority | fixture spawn and unknown raises |
| `lib/tightbeam/gateway.ex:2361-2370` | tune whitelist, parse and provider mapping | registry parse/query | validate → readiness → deliver → persist → barrier |
| `lib/tightbeam/gateway.ex:2437` | persisted harness default-to-Claude decode | `Harness.parse!/1` | unknown persisted value raises |
| `lib/tightbeam/gateway.ex:2594-2634` | harness/provider maps | `credential_provider/0` and registry filtering | credential readiness and transition scoping |
| `lib/tightbeam/gateway.ex:2636-2693` | one-harness provider runtime stop/capture/start | enumerate all registry modules matching `credential_provider/0` | immutable capture and post-success publication; fixture match/nonmatch |
| `lib/tightbeam/gateway.ex:3515-3537` | two-harness model inference and provider map | registry iteration; provider from matched catalog entry | zero/one/multiple semantics |
| `lib/tightbeam/homes.ex` | rails filenames and projection writer | `reconcile_home/3`; home path helper stays neutral | reconciliation preserves every credential and emits no copy/link command |
| `lib/tightbeam/identity.ex:19,95-104,312-329` | guidance prose and skill discovery paths | guidance moves into harness session configuration; skill paths/effects into `materialize_skills/3` | local skill materialization parity |
| `lib/tightbeam/model_catalog.ex:13,29-51,70-161` | closed registry and harness→provider map | registry plus catalog-entry provider stamp | provider authority and registry-driven APIs |
| `lib/tightbeam/model_catalog.ex:170-215,369-372` | transport/path/parser dispatch | `fetch_catalog/1` per harness | both current catalog fixtures and third fixture |
| `lib/tightbeam/org.ex:74-75` | persisted harness/provider `CHECK` enums | persisted-enum carve-out; additive registry-derived DDL literal at schema construction | fixture suite recreates and stores third harness |
| `lib/tightbeam/placement.ex:526-704` | probe provisioning and complete local/remote launch recipes | `prepare_launch/3`, `probe_cli/1`, `session_config/2` | probe destruction/config/model/attestation; local/remote token injection |
| `lib/tightbeam/placement.ex:794-914` | adapter/CLI lookup, token env, provider mapping, skill paths | `ensure_adapter/1`, `probe_cli/1`, `credential_provider/0`, `materialize_skills/3` | requested adapter re-check, CLI pinning, auth/subagent handlers |
| `lib/tightbeam/placement.ex:923-1060` | local/remote home projection, remote preservation, rails/auth filenames | `reconcile_home/3` owns local and remote effects | railed/lawless and local/remote preservation parity |
| `lib/tightbeam/rails.ex:26-37,116` | descriptive harness mechanics literals | documentation carve-out; the scan strips docs and checks the executable remainder | literal scan |
| `lib/tightbeam/spinup.ex:16-214` | per-harness readiness, combined install literal, credential paths | harness `ensure_adapter/1` and `credential_ready?/2`; registry-wide `install_package/0` combiner | combined one-command install and requested executable re-check |
| `lib/tightbeam/subagent_markers.ex:111,116-260` | closed type and private envelope decode | dispatch to `classify_subagent_event/1`; module consumes neutral result | both harness classification fixtures |
| `lib/tightbeam/subagent_markers.ex:26` | persisted harness `CHECK` enum | persisted-enum carve-out; registry-derived DDL literal at schema construction | fixture marker persists |
| `lib/tightbeam/containment.ex:23-28` | Claude-derived static write grants/comment | concatenate registry `containment_additions/0` | existing profile parity |

## Cross-language boundary

| Baseline site | Coupling | Destination / carve-out | Required proof |
|---|---|---|---|
| new route and boot file | no current projection boundary | opaque `wire_projection/0`; route and boot-time `harnesses.json` are its sole Elixir consumers | exact-call-site and decoded-key enforcement |
| `lib/tightbeam/wire/router.ex` | route surface absent | authenticated `GET /harnesses` serving the same opaque bytes | file/route byte identity |
| `lib/tightbeam/boot.ex` and gateway composition | boot persistence absent | write `harnesses.json` beside `gateway.json` on every boot | offline CLI fixture |
| `cli/src/args.rs:215,223,281,779-783` | two help lists, named example, default list | fetched projection; neutral `tightbeam doctor` pointer without projection | fixture appears; absent names do not |
| `cli/src/ceremonies.rs:153-157,226-248` | assimilation closed-world validation | projection wire names | fixture validates and defaults |
| `cli/src/ceremonies.rs:271-275` | embedded adapter package set | projection install-package fields | fixture package provisioned |
| `cli/src/ceremonies.rs:87-132` | provider-owned onboarding ceremony | provider-ceremony carve-out; unchanged | onboarding tests |
| `cli/src/probe.rs:155,215,338-352,413-522,884-902` | static marker scan and static string lifetimes | projection process markers/wire names | positive and negative marker fixtures |
| `cli/src/args.rs`, `cli/src/ceremonies.rs`, `cli/src/probe.rs` test modules | current-name literals | test-oracle carve-out, reconciled/additive where closed-world | conformance round trip and negative help assertions |
| `cli/src/dispatch.rs:671-682` | request serialization fixture | test-oracle carve-out | serialization parity |

## Tests and documentation carve-outs requiring reconciliation

Harness-name literals in ordinary test setup and conformance worlds are parity
oracles, not production coupling. They remain valid unless their subject is a
closed world. The specifically closed-world subjects are:

| Site | Classification | Required reconciliation |
|---|---|---|
| `test/archetypes_test.exs:180-184` (spec's former `:562` anchor) | test oracle with exact two-name message | expected valid-name text derives from registry while still rejecting the bad value |
| `test/gateway_test.exs` model-inference probe (spec's former `:638` anchor) | test oracle with two-clause probe | registry-driven zero/one/multiple probe including fixture |
| doctor test in `test/mix_tasks_test.exs` (spec's former `tightbeam_doctor_test.exs:29` anchor) | test oracle with two-inventory catalog | registry-driven inventory including fixture |
| `test/model_catalog_test.exs`, `test/spinup_test.exs`, `test/placement_test.exs`, `test/homes_test.exs`, `test/acp_adapter_test.exs`, `test/subagent_markers_test.exs` | parity oracles | retain subjects and add the spec's seam/parity cases |
| `docs/**`, `priv/**`, `scripts/**`, test fixtures | docs/fixture carve-out | no production dispatch; names may remain as examples/oracles |

## Credential kinds and the seam surface

A host holds one credential per provider, of either KIND (API key or
subscription), recorded in `credential.json`. Three seams dispatch on it; the
rest do not, and the split is worth stating because it decides where a kind
argument belongs.

| Seam | Kind-dispatched? | Why |
|---|---|---|
| `prepare_launch/3` | YES for claude, NO for codex | claude reads subscription credentials from its exact config home and injects only API keys through the kind-specific environment variable; codex reads its own `auth.json`, so its plan is kind-invariant — pinned by running both kinds through the conformance vectors rather than assumed |
| `fetch_catalog/1` | YES, both | claude: one route, two headers. codex: two ROUTES answering in two SHAPES, so two derivations |
| `credential_live?/3` | YES, both | no single call authenticates both kinds on either provider |
| `credential_ready?/2`, `reconcile_home/3`, `owned_home_entries/0` | NO | they name the exact home and credential file; reconciliation does not own that file |

The kind is never read by a harness module. It is resolved by the caller that
already knows `{host, provider}` — `ModelCatalog`, `Placement`, the e2e
preflight — and injected, so `Tightbeam.Credentials` stays the one authority and
the harness modules stay stateless.

## Capacity reporting seam

Quota usage is part of the harness behaviour. `capacity_reporting?/0` and
`capacity_usage/2` are required, so a new harness either reads its usage or
returns `{:unsupported, reason}`; the shared conformance suite checks the
`capacity_usage` vector for every registered harness. Capacity tracking finds
probing through `Tightbeam.Harness.all/0` and keeps no harness or provider list
of its own. Optional `capacity_shared_account/1` lets a harness register the
shared login it already holds on a host; capacity runs that registration at
start and on each refresh cycle. `Tightbeam.Credentials` finds the harness for a
credential provider from `credential_provider/0` and
`runtime_credential_providers/0`, and the credential file from the optional
`credential_file/0`, so registering a harness needs no edit there.

## Sandbox seam

`sandbox_needs/3` and `sandbox_home/2` are required. The first names the domains,
paths, programs and environment variables a harness needs inside an archetype's
sandbox, or refuses the launch. The second says what a sandboxed session's
private home starts with: the account's sign-in, settings to copy, and what
outlives a launch. The shared conformance suite checks both for every registered
harness, and that no harness asks to write the home other sessions use.
`Tightbeam.Sandbox` builds the launch from the answers and never matches on a
harness.

## Registry facts about a harness

The gateway asks the registry, not the harness's name, how a harness is installed
and signed in. A row in `priv/harness_registry.json` may say:

- `"adapter": "host-program"`: it runs a program from the host's `PATH` and
  needs no npm adapter. The optional `adapter_path/1` callback names the program.
- `"optional": true`: a host without it has no setup problem.
- `"borrows_sign_ins": true`: it uses the API keys other harnesses hold. It
  never owns a provider, a login account or a sign-in flow. It is not the implied default
  while a harness that owns a sign-in is installed, and a model both offer
  goes to the owner. A host without its program shows no readiness row or warning.
- `"spawn_probe_rails": true`: it runs rails whose check is `spawn-probe`.

`recovery_check(target, home, model, timeout_ms)` is required for every registered
adapter, including dormant entries. The common recovery dispatcher resolves the
held login, validates account identity and version, then calls the adapter. The
result is `{:succeeded, nil}` or `{:failed | :inconclusive | :uncheckable, reason}`.
Only a fresh successful provider request can establish recovery. Cached usage is
never positive recovery evidence. A negative, unavailable or inconclusive check
retains the hold; the existing reset path remains available.

Claude and Codex delegate to the existing CLI transport, retaining their capability
inspection, authentication preflight and supported model fallback. OpenCode uses
its launcher check. Antigravity uses its pinned headless CLI check with held-model readback and a private copied login home. Pi and Cursor
use ordinary placement, credential preflight, home projection and ACP model
selection in a separate recovery conversation and workspace; permission callbacks
are refused. Cursor's local-only execution identity applies to checks as to turns.
The conditional fixture adapter exercises the same ACP transport with synthetic
input; fixture replies are not evidence about a real provider.

A capability-specific exception must be explicit, give its concrete reason and
actual return-to-service path, and exercise that path in conformance. The existing
Claude Keychain-only case cannot authenticate the scratch CLI probe: it returns
uncheckable and a queued ordinary turn trials the login at its recorded reset.
Antigravity retains its reviewed automatic reset fallback alongside positive early probing; `RecoveryProbe.reset_lifts?/1` carries that policy. No other adapter-wide schedule-only exception is declared here. Being dormant, optional,
or lacking a quota usage API does not imply that an adapter cannot enter a hold.

### Recoverable quota-hold producers

The following is source evidence, not new real-provider evidence. All six
registered harnesses use the shared turn failure assessment and observation path;
adapter-specific evidence can refine its classification and scope.

| Producer | Model and route evidence | Recovery behavior |
| --- | --- | --- |
| Ordinary failed turns (`observe_turn_failure_in_txn/6`) | Exact `harness-turn:<seq>:<class>` correlation joins the persisted turn model; account outage tracking retains the failed turn's account. | Existing account-selection recovery and shared-route recovery remain in use. |
| Terminal turn observations (`observe_terminal_in_txn/5`) | Same exact turn correlation and persisted model. | Same snapshot and recovery scheduler. |
| Codex/Claude switch compaction (`observe_compactor_failure/2`) | The selected compactor model and resolved account slot/version and serving revision are carried as structured `recoveryRoute` in the observation's lifecycle event, before the hold reaction. | Snapshot consumes that exact route. A named account is probed only at its captured identity/version; its serving revision is refreshed at cycle construction after validating the same account, host, harness, slot, version and signed-in state. Mixed ordinary routes retain ordinary account-selection expansion. It is never replaced with the current serving account. |
| Provider sign-in invalidation and confirmed unusable logins | These explicitly produce `auth-dead`, not quota holds. | Existing authentication restoration behavior; they do not enter the quota recovery scheduler. |
| Model-specific compactor limits | `ModelRateLimit.record_compactor_attempt/2` retains model and account evidence. | These steer the affected model; they do not create a harness-wide quota hold. |

A shared-only hold attributable entirely to bound compaction observations can
resolve after every exact bound route succeeds at the current login and serving
versions. This does not select a new serving account or release an aggregate
account-route park. Ordinary and mixed holds retain their existing witness rules.

Successful managed shared-login re-onboarding uses the existing sign-in renewal
notification after the login commit. A credential-change or verified
credential-renewal notification validates that
the same account ID, slot, harness and host remain eligible and signed in. If its
version changed, a renewed structured recovery route records the current version.
The model remains unchanged. This version refresh is not proof of recovery: a
fresh successful probe is still required, and old-version results cannot resolve
the hold. A
version change without that notification remains uncheckable until the supported
credential-change/renewal path runs. Disabled, removed or moved accounts are not
substituted with another login.

Historical compactor incidents without structured route evidence remain
uncheckable unless another exact constituent route exists; the model is never
reconstructed from their human-readable cause. Normal scheduled-reset behavior
is unchanged. No live impact is claimed from this source audit.

HB-07 iterates `Harness.known()` plus the fixture, rather than enabled entries
alone. Consequently dormant Cursor runs the full existing manifest vector suite
in addition to the required callback assertion. This is source/fixture coverage;
actual provider recovery and dedicated execution-identity behavior still require
the separately recorded boundary and lifecycle evidence.

## Findings

Every discovered production coupling maps to a required seam operation,
registry use, persisted-enum carve-out, provider ceremony/store carve-out, or
cross-language consumer. There are no unmapped sites in the baseline scan.
