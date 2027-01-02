# Harness support

Cursor is gateway-local only. Do not promise remote placement or parity with
Claude or Codex. Its column states only a local contract or a named divergence.

| Capability | claude | codex | cursor | Mechanism and limits |
|---|---|---|---|---|
| CAP-001 sessions/turns/cancel/load | parity | parity | local ACP contract | Shared ACP session seam. |
| CAP-002 model + effort | `DIV-MODEL-CLAUDE-ENVIRONMENT` | parity | local authenticated inventory; no separate effort | Cursor advertises only the intersection of its authenticated inventory and ACP-selectable refs. |
| CAP-003 slash commands | parity | parity | ACP passthrough only | Cursor vendor vocabulary is not enumerated or promised. |
| CAP-004 projected identity | parity | parity | local instruction projection | Cursor receives identity as harness instruction metadata. |
| CAP-005 native skills | parity | parity | local `.cursor/skills` projection | Cursor materializes the reserved namespace under `.cursor/skills`. |
| CAP-006 vendor-native skills/commands | parity | parity | local additive preservation | Cursor keeps the skills and commands outside Tightbeam's owned set. |
| CAP-007 gate statutes | parity | parity | `DIV-RAILS-CURSOR-UNMAPPABLE-BEFORE-HOOK` | Cursor runs gate statutes as before hooks. MCP tools and matchers with no enforcing before-event are refused. |
| CAP-008 future block/check tiers | reserved divergence | reserved divergence | reserved divergence | No allow/ask/rewrite support is claimed. |
| CAP-009 credential lifecycle | parity | parity | local API-key readiness; no harvest | Readiness and rotation use the banked `auth/cursor/api-key`; Tightbeam harvests no Cursor credential. |
| CAP-010 token environment | parity | parity | local API-key injection | Cursor injects only `CURSOR_API_KEY`; no subscription longevity is claimed. |
| CAP-011 onboarding | parity | parity | `DIV-CURSOR-API-KEY-ONLY` | Cursor onboarding requires `--api-key`; subscription launches are unsupported and inject no key. |
| CAP-012 progress | parity | parity | local ACP contract | Shared ACP seam; Cursor's is subject to the Cursor adapter. |
| CAP-013 usage telemetry | parity | parity | local ACP contract | Shared ACP seam; Cursor's is subject to the Cursor adapter. |
| CAP-014 compaction | `DIV-COMPACTION-CLAUDE-ABSENT` | `DIV-COMPACTION-CODEX-UNPROJECTED` | `DIV-COMPACTION-CURSOR-UNPROJECTED` | Cursor exposes no projected compaction event. |
| CAP-015 hash-gated homes | parity | parity | local home projection | Cursor owns only `cli-config.json` and compiled `hooks.json`; everything else in the home is preserved. |
| CAP-016 harness switching | shared handoff | shared handoff | local handoff contract | Tightbeam retains the session, transcript and assignments. By default, the first destination prompt includes a bounded handoff. |
| CAP-017 auth-event classification | `DIV-AUTH-CLAUDE-UNKNOWN` | parity | `DIV-AUTH-CURSOR-UNSUPPORTED` | Cursor classifies every auth event as `:unknown`. |
| CAP-018 credential liveness | authenticated Anthropic models probe | authenticated ChatGPT account probe | `DIV-CREDENTIAL-LIVE-CURSOR-NO-FIXTURES` | Claude and Codex classify a bounded authenticated probe as live, dead, or unknown. Cursor returns `{:unknown, :no_captured_cursor_liveness_fixtures}`; unknown is INCOMPLETE. The fixture harness names `DIV-CREDENTIAL-LIVE-FIXTURE-NO-PROBE`. |
| CAP-019 quota usage | OAuth usage windows | OAuth usage windows | `DIV-CAPACITY-CURSOR-UNSUPPORTED` | Every harness implements `capacity_reporting?/0` and `capacity_usage/2`; capacity tracking finds probing through the registry. Antigravity reads `agy usage --json` per host. Pi and the fixture harness without a reading answer `{:unsupported, reason}`, which capacity reports as `CAPACITY_UNSUPPORTED`. |
| CAP-020 provider accounts | own login home per account; `claude auth login` | own login home per account; `codex login --device-auth` | `DIV-CURSOR-MACHINE-WIDE-API-KEY` | Every adapter implements the `Tightbeam.Harness` account callbacks; Pi and Antigravity accounts work the same way. Cursor keeps one API key per machine. |
| CAP-021 archetype sandbox | sibling conversations hidden | sibling conversations hidden; fresh conversation on entering or leaving | sibling conversations hidden; fresh conversation on entering or leaving; the Cursor launcher must come from the running Tightbeam release ([procedure](https://github.com/clickety-clacks/tightbeam/blob/main/docs/UPGRADE.md#cursor-agents-in-an-archetype-sandbox)) | Every adapter declares its needs through `sandbox_needs/3` and its private home through `sandbox_home/2`. Linux and macOS. Do not rely on sandboxed Cursor agents, or sandboxed Antigravity on Google's live model, until you have checked them on your installation. |
| Steer current turn | `DIV-STEER-CLAUDE-SETTLING-WINDOW` | codex-acp 2.18.0 `_session/steering` (codex `turn/steer`) | `DIV-STEER-CURSOR-NO-EVIDENCE` | Each running adapter reports support from its own `initialize` reply; only Codex steers. claude-agent-acp 0.120.1 can answer `injected` for a turn that is already ending, and pi-acp 0.0.36 for a message pi delivers with the next prompt, so both report unsupported; Antigravity is unsupported because agy documents no acceptance reply. A steered message joins the running turn; nothing is queued or stopped. `tightbeam steer --session --turn --text` sends one; `steer_delivery_uncertain` (including a bare `failed` reply) may have arrived and must not be resent automatically. See [docs/steer-current-turn.md](https://github.com/clickety-clacks/tightbeam/blob/main/docs/steer-current-turn.md). |
| Parent-attributed subagent markers | claude-agent-acp 0.79.0 native lifecycle updates | codex-acp 2.18.0 native lifecycle updates | `DIV-SUBAGENT-CURSOR-UNSUPPORTED` | Tight Beam consumes public `subagent_spawned` and `subagent_state_update` events without private source rewrites. Cursor start/stop envelopes are skipped; never predicate obligations on subagent markers. |

## OpenCode

OpenCode runs `opencode acp` from the host's `PATH`, on the gateway and on satellites.
The behavior below is documented for OpenCode 1.19.6; other versions may behave differently.

| Capability | OpenCode | Mechanism |
|---|---|---|
| CAP-001 sessions/turns/cancel/load | parity | Shared ACP session seam, one process per host. The launcher names a missing conversation. |
| CAP-002 model + effort | parity | `model` and `effort` ACP options; catalog from `opencode models`. |
| CAP-004 projected identity | parity | The Tightbeam plugin adds the per-directory carrier to the system prompt. |
| CAP-005 native skills | parity | `.tightbeam/opencode/skills`, named in the private configuration. |
| CAP-007 gate statutes | parity | `tool.execute.before` in the Tightbeam plugin runs the compiled command hooks. |
| CAP-009/010/011 credentials | borrowed API keys | The launcher reads other harnesses' API keys on that host. No subscription, no onboarding of its own. |
| CAP-013 usage telemetry | parity | ACP `usage_update`. |
| CAP-014 compaction | `DIV-COMPACTION-OPENCODE-UNPROJECTED` | OpenCode compacts, without an event Tightbeam projects. |
| CAP-017 failures | typed turn failures | `opencode_provider_limit` for a used-up OpenCode plan, with its reset when the provider gave one, `opencode_turn_failed` with its status. |
| CAP-018 credential liveness | unknown | The harness that owns a key proves it. |
| CAP-019 quota usage | unsupported | API keys and local endpoints report no subscription quota. |
| CAP-020 provider accounts | none | The machine's default Anthropic and OpenAI keys, and the OpenCode Go key of the account serving Pi. |
| CAP-021 archetype sandbox | sibling conversations hidden; fresh conversation on entering or leaving | Its private home keeps its own `opencode.db`. |
| Recovery check | own check | `recovery_check/4` asks the held model for one word in a throwaway home. |
| Parent-attributed subagent markers | `DIV-OPENCODE-ACP-NO-SUBAGENT-EVENT` | No start or stop event. |
| Steer current turn | `DIV-STEER-OPENCODE-NO-ACCEPTANCE` | A second prompt joins the running loop but answers only at idle, so no acceptance is knowable; reported unsupported. |

All Cursor support above is local-only and subject to the Cursor adapter.

## Recovery after quota holds

Every registered harness implements `recovery_check/4`, including dormant
adapters. Codex and Claude retain their CLI checks; OpenCode uses its launcher,
Antigravity its pinned headless held-model CLI check, and Pi and Cursor use temporary tracked ACP
recovery processes. Cursor retains its dedicated local execution identity and
rails checks. A fresh successful response is required: cached capacity cannot
prove recovery. Quota refusals, unknown responses, failed cleanup and timeouts
retain the hold.

Antigravity retains automatic reset recovery alongside its positive early check.
For other probe-capable parked routes, reaching a reset schedules a recovery probe;
it does not by itself lift the hold. This also applies to an assumed Pi reset.
A positive check enables ordinary admission. Existing explicitly supported
reset-trial behavior, including Claude's Keychain-only scratch-probe limitation,
remains available. A check names its held model and login; it must not silently
use another login or reconstruct a model from diagnostic text.

## Interrupted prompts

Outside shutdown, an Antigravity prompt returning `cancelled` also records
`failed_unknown`: cancellation does not undo earlier tool effects. A locally
refused permission followed by an empty prompt result uses the same existing
unknown-outcome recovery route. Useful partial replies remain visible alongside
the failure, including during drain and terminal-transaction retry; a completed
reply after a refused command still delivers normally.
The existing dispatcher/parent recovery decision retains control over replay and
assignment custody. These outcomes do not change tool permission policy or host
sandbox restrictions.

A typed prompt shutdown or shutdown cancellation is recorded as `failed_unknown`.
The pinned Claude adapter also reports an SDK stream ending before the active
prompt has a result as an unknown outcome. A real recorded result, including one
held for background work, stays authoritative; an ordinary `end_turn` during drain
still completes normally. Explicit gateway cancellation keeps its canceled state.

Unknown outcomes retain assignment custody and any effects already performed.
Existing recovery routes the continuation decision to the active assignment opener
or session parent instead of automatically replaying the prompt. For an open
assignment without either recipient, it asks the owner's Main session. If no
recipient is active, the interrupted assignment remains held; recovery can deliver
the same question once a recipient becomes available. Ordinary unlinked messages
retain their existing parentless health recovery policy.
