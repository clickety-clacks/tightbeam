---
name: tightbeam-harnesses
description: Per-harness capability support matrix (Claude, Codex, Cursor, Pi, and OpenCode) — what works where and by what mechanism. Consult before promising or relying on a harness-specific capability.
---

Per-harness capability support: FACTS, not guesses. Consult this before
promising any capability on a specific harness; a capability not listed here
diverges nowhere. Never say "probably" about a row below.

Cursor is gateway-local only. Do not promise remote placement or parity with
Claude or Codex. The Cursor rows below state only a local contract or a named
divergence; each Cursor capability is local ACP behavior subject to the Cursor adapter.

OpenCode is available on a host when `opencode` is on its `PATH`. It has no
sign-in of its own and uses the machine's default Anthropic and OpenAI API keys, the
OpenCode Go key of the account serving Pi, and the named local providers. It never uses a Claude or ChatGPT
subscription. Its model names are `provider/model`.

The full support table is in `harness-support.md`.

- CAP-001 sessions/turns/cancel/load: Claude, Codex, Pi, and OpenCode PARITY; Cursor has
  a local ACP contract.
- CAP-002 model+effort: Codex, Pi and OpenCode PARITY; Pi uses provider/model values and
  `thought_level`. OpenCode's efforts are the variants it lists for the model;
  with no effort named it uses the first one, which can be `none`. A tune during
  an OpenCode turn applies after that turn. Claude
  `DIV-MODEL-CLAUDE-ENVIRONMENT` because its offered set can depend on cwd and
  settings. A refusal must preserve a loaded session. Cursor's local
  authenticated inventory is intersected with its ACP-selectable refs. Cursor
  exposes no separate effort.
- CAP-003 slash commands: PARITY passthrough. Claude
  `/clear /compact /model` are verified. Codex vocabulary includes `/status
  /mcp /skills /review /compact /logout /new /clear`, plus configured skills
  and domain commands. Pi exposes `/compact /autocompact /export /session
  /name /steering /follow-up /changelog`, plus its discovered commands and
  skills. OpenCode exposes `/compact` and its discovered commands and skills.
  Cursor has local ACP passthrough, but its vendor vocabulary is not
  enumerated or promised.
- CAP-004 projected identity: Tightbeam delivers identity as Claude system-prompt append metadata and
  Codex developer-instruction metadata. Apply changed Claude guidance at the
  next cold load; do not claim guidance-only warm refresh. Retain the dr4409
  Codex new/resume/load transport anchors until an equivalent channel is
  accepted. Keep session guidance separate from skill materialization and
  shared homes. A malformed, missing, or wrong-session identity must fail
  closed; do not use hook source inspection as proof of authenticated
  first-request delivery. Pi uses its Tightbeam-owned global
  `before_agent_start` extension reading the reserved per-cwd identity carrier.
  OpenCode's Tightbeam-owned plugin adds the same carrier to the system prompt of
  every request. Cursor has local harness instruction metadata.
- CAP-005 native skills: PARITY progressive disclosure under `.claude/skills`,
  `.codex/skills`, `.pi/skills`, and `.tightbeam/opencode/skills`. Cursor materializes local skills under
  `.cursor/skills`. Tightbeam owns `tightbeam__*` only.
- CAP-006 vendor-native skills/commands: preserved additively. Pi is PARITY.
  Cursor keeps the skills and commands outside Tightbeam's owned set.
- CAP-007 gate statutes: Claude uses PreToolUse settings and Codex uses
  PreToolUse hooks after the fail-closed boot wiring-check. Pi's Tightbeam-owned
  global `tool_call` extension runs the same compiled command hooks before
  execution and passes the fail-closed wiring check. OpenCode's Tightbeam-owned
  plugin runs them in `tool.execute.before`; a session whose plugin did not
  load is refused. Cursor compiles faithful
  before hooks, but negatively refuses MCP and every matcher with no enforcing
  before-event as `DIV-RAILS-CURSOR-UNMAPPABLE-BEFORE-HOOK`.
- CAP-008 future block/check tiers: reserved named divergence on every harness;
  do not claim allow/ask/rewrite support.
- CAP-009 harness-home credential ownership: use one regular credential file
  per exact machine/harness home for Claude, Codex, and Pi. Reconciliation must not
  copy, link, or harvest it. Preserve the non-rotating Claude setup-token
  contract and the single Codex refresher; do not claim rotation or
  provider-longevity parity. Cursor instead has a local owner-only API-key bank,
  projects only non-secret preferences, and harvests nothing. OpenCode owns no
  credential: each launch writes its private file from the other harnesses' API keys.
- CAP-010 token environment: Claude, Codex, and Pi retain their current mechanisms.
  Cursor locally injects only `CURSOR_API_KEY`. No subscription-longevity
  equivalence is claimed.
- CAP-011 onboarding: Claude, Codex, and Pi use `tightbeam onboard <provider>`.
  OpenCode needs no onboarding of its own.
  Cursor is API-key-only `DIV-CURSOR-API-KEY-ONLY`.
  Subscription vectors are explicitly unsupported, fail closed, and inject no key.
- CAP-012 progress: Claude, Codex, Pi, and OpenCode provide rich ACP updates. Cursor has a local
  ACP contract, subject to the Cursor adapter.
- CAP-013 usage telemetry: Claude, Codex, and OpenCode emit usage. Pi has
  `DIV-USAGE-PI-UNPROJECTED` because pi-acp exposes session stats only through
  `/session`, not Tightbeam's usage event channel. Cursor has a local ACP
  contract, subject to the Cursor adapter.
- CAP-014 compaction: Claude `DIV-COMPACTION-CLAUDE-ABSENT`; Codex
  `DIV-COMPACTION-CODEX-UNPROJECTED`; Pi supports `/compact` and `/autocompact`
  but Tightbeam does not project their structured lifecycle, so
  `DIV-COMPACTION-PI-UNPROJECTED`; OpenCode compacts by itself and on `/compact`,
  also unprojected, `DIV-COMPACTION-OPENCODE-UNPROJECTED`; Cursor
  `DIV-COMPACTION-CURSOR-UNPROJECTED`.
- CAP-015 hash-gated homes: Claude, Codex, Pi, and OpenCode preserve their owned entries.
  Cursor has a local contract and owns only `cli-config.json` and compiled `hooks.json`.
- CAP-016 harness switching: The Tightbeam session, transcript and assignments
  continue across a switch. By default, the first turn in the destination
  harness receives a bounded handoff from the prior conversation. Cursor's
  support remains gateway-local.
- CAP-017 auth-event classification: Claude `DIV-AUTH-CLAUDE-UNKNOWN`; Codex
  classifies account updates; Pi has `DIV-PI-ACP-NO-AUTH-EVENT` because pi-acp
  emits no account event. OpenCode emits none either; its launcher turns a rejected
  key or a used-up plan into a typed turn failure. Cursor is always unknown under
  `DIV-AUTH-CURSOR-UNSUPPORTED`.
- CAP-018 credential liveness: Claude, Codex, and Pi use bounded authenticated probes.
  Claude calls `GET /v1/models?limit=1`; Codex calls
  `GET /backend-api/wham/accounts/check`; Pi makes a minimum-size
  `gpt-5.6-luna` Responses request with the banked OpenCode Go key. `:live`
  passes, `:dead` fails, and
  `:unknown` is always INCOMPLETE. OpenCode answers unknown, because the harness
  that owns a key proves it.
  Cursor cannot check a credential and returns unknown under
  `DIV-CREDENTIAL-LIVE-CURSOR-NO-FIXTURES`; unknown is INCOMPLETE.
- CAP-019 quota usage: every harness implements `capacity_reporting?/0` and
  `capacity_usage/2`, so `tightbeam capacity` discovers usage probing from the
  registered adapters alone. Claude and Codex read their OAuth usage windows.
  Antigravity reads `agy usage --json` for each host that holds its shared
  login; a host registered or provisioned later shows up on the next capacity
  refresh cycle, without a restart. Pi, Cursor and OpenCode answer
  `{:unsupported, reason}` and report `CAPACITY_UNSUPPORTED`.
- CAP-020 provider accounts: every harness adapter implements the account
  callbacks in `Tightbeam.Harness`, so Claude, Codex, Pi and Antigravity each
  sign in, serve and remove more than one account, each in its own login home
  (`tightbeam onboard <provider> --account new --label <label>`). Claude, Codex
  and Antigravity run their vendor's own sign-in, for the machine default too;
  Pi banks an OpenCode Go key read from stdin. Adapters also name how an API
  key is checked and staged, and any local-only launch work. OpenCode has no
  accounts of its own; it uses the OpenCode Go key of the account serving Pi. Cursor keeps one
  API key per machine under `DIV-CURSOR-MACHINE-WIDE-API-KEY`. With
  `account-switching` on for a harness (off by default), unpinned Claude,
  Codex, Pi and Antigravity sessions move to another account when theirs runs
  out; each adapter recognises its own provider's error in
  `failure_evidence/2`. A conversation its harness no longer has is replaced by
  a fresh one that receives the session's recent history, on every harness;
  each adapter recognises that answer in `conversation_missing?/1`. If the
  adapter reports that a prompt could not start because its unused
  conversation disappeared, Tightbeam replaces it and retries the same
  prompt. See
  [docs/provider-accounts.md](https://github.com/clickety-clacks/tightbeam/blob/main/docs/provider-accounts.md).
- Steer current turn: only Codex steers (codex-acp 2.18.0, codex `turn/steer`
  with the running turn as `expectedTurnId`). Each running adapter reports
  support from its own `initialize` reply through `live_steering/1`. Claude
  `DIV-STEER-CLAUDE-SETTLING-WINDOW`: claude-agent-acp 0.120.1 can answer
  `injected` for a turn that is already ending. Pi reports unsupported because
  pi-acp 0.0.36 can answer `injected` for a message pi delivers with the next
  prompt. OpenCode `DIV-STEER-OPENCODE-NO-ACCEPTANCE`; Cursor
  `DIV-STEER-CURSOR-NO-EVIDENCE`; Antigravity documents no acceptance reply.
  See [docs/steer-current-turn.md](https://github.com/clickety-clacks/tightbeam/blob/main/docs/steer-current-turn.md).
- CAP-021 archetype sandbox: with `TIGHTBEAM_ARCHETYPE_SANDBOX` on (off by
  default), an archetype's `[sandbox]` runs its agents in an operating system
  sandbox on Linux and macOS hosts. Every adapter declares what its
  harness needs inside through `sandbox_needs/3`, and what the session's private
  harness home starts with through `sandbox_home/2`. Hooks, skills and tool
  servers added to the account's own home do not apply inside. Other agents'
  conversations on the same account are hidden. Codex, Antigravity, Cursor and OpenCode
  agents start a fresh conversation when they enter or leave a sandbox. Do not
  rely on sandboxed Cursor agents, or sandboxed Antigravity on Google's live
  model, until you have checked them on your installation. See [docs/SANDBOX.md](https://github.com/clickety-clacks/tightbeam/blob/main/docs/SANDBOX.md).
Pi also has `DIV-PI-ACP-NO-SUBAGENT-EVENT`: pi-acp does not emit the ACP
subagent start/stop envelopes Tightbeam's lineage recognizer consumes.

OpenCode has `DIV-OPENCODE-ACP-NO-SUBAGENT-EVENT` for the same reason.

Cursor subagent start/stop envelopes are unsupported as
`DIV-SUBAGENT-CURSOR-UNSUPPORTED`; Tightbeam skips them, so do not predicate
obligations on them.

If a harness behaves differently from what this skill says, tell the operator
and do not rely on that row.


See [harness-support.md](harness-support.md) for the full support table and its limitations.
