# Provider accounts

Provider accounts are opt-in. Set `TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED=1` on the gateway to allow multi-account operations.

Every harness supports more than one account: Claude, Codex, Pi and Antigravity. Each account signs in to its own login home, so its credentials never mix with another account's. All logins of one harness share that harness's conversation history, so a session can resume on whichever account serves it.

## Signing in

`tightbeam onboard <provider> --account new --label "<label>"` adds an account. Use the account ID in place of `new` to sign that account in again; the new login replaces the old one only when it finishes.

| Harness | Provider | Sign-in |
| --- | --- | --- |
| Claude | `anthropic` | Claude's own `claude auth login --claudeai`, run in the account's login home. |
| Codex | `openai` | Codex's own `codex login --device-auth`, run in the account's login home. |
| Pi | `opencode-go` | An OpenCode Go API key, read from stdin: `printenv OPENCODE_API_KEY \| tightbeam onboard opencode-go --account new --label Work`. |
| Antigravity | `antigravity` | Antigravity's own Google sign-in, run in a private profile at the account's login home through the verified Antigravity runtime. |

The sign-in step comes from the harness adapter: the gateway asks the adapter how to sign in, the CLI carries that step out, and the adapter confirms the sign-in before the account is marked signed in. A machine's default Claude, Codex or Antigravity subscription (`tightbeam onboard anthropic`, `tightbeam onboard openai` or `tightbeam onboard antigravity` without `--account`) uses the same step. Claude's and Antigravity's machine defaults sign in to a fresh login home for the shared login, which their adapters then launch from. Pi has no default subscription: its accounts sign in with an OpenCode Go key. Cursor keeps one API key per machine (`tightbeam onboard cursor --api-key`) and has no separate accounts. OpenCode has no accounts either: it uses the machine's default Anthropic and OpenAI API keys, the OpenCode Go key of the account serving Pi, and local providers. See [OpenCode](AGENTS-AND-SETTINGS.md#opencode).

Signing in again on a machine's default login, with a subscription or an API key, marks its account signed in, and messages held because that login needed a sign-in then run.

### The sign-in step, for harness adapters

`account_sign_in/3` in `Tightbeam.Harness` returns one of two steps. The CLI knows nothing else about the harness.

- `"program"` runs the vendor's own sign-in: `argv` with `env` set and every name in `unset` removed. A bare program name is looked up on the signing host's search path. Optional fields:
  - `"label"`: what the operator is told is running.
  - `"deliverable"`: `"browserUrl"` or `"deviceCode"`, what the program prints that the operator needs while it runs. The CLI delivers it to the operator as soon as it appears. Output that does not parse is delivered as its last lines instead.
  - `"deliverableAfter"`: the vendor's own words the deliverable follows in its output. The CLI reads the URL or code after them, so no vendor wording lives in the CLI.
  - `"deliverableTimeoutSeconds"`: how long that deliverable stays good.
  - `"expect"`: absolute paths the program must leave non-empty. Use it for a vendor sign-in that exits zero when it is cancelled.
- `"secret"` reads a value from stdin and writes `template` to `path`, with every `{{secret}}` string replaced by the value.

A machine's API key (`tightbeam onboard <provider> --api-key`) is staged the same way. The adapter's `api_key_sign_in/3` returns a step for the staging directory. The CLI reads the key from stdin and checks it with the provider first, then runs the step. The step names that check as `"validate"`: the one request to make (`"method"`, `"url"`, `"headers"` and an optional JSON `"body"`, filled from `{{secret}}`, `{{secretBasic}}`, `{{requestId}}` and `{{model}}`), the `"model"` setting it needs, if any, and the `"rejectedStatuses"` that mean the key itself is bad. It also names `"keyVariable"`, the environment variable shown in the hint for piping the key in. A `"secret"` step writes the key through its template. A `"program"` step with `"stdin": "secret"` runs the program with the key on stdin (Codex's `codex login --with-api-key`), so the key never appears in an argument or the environment. A harness without `api_key_sign_in/3` takes no API key.

Other credential rules are also the adapter's:
- `credential_auth_dir/2` names a store outside every harness home (Cursor's API key). Tightbeam banks the credential there in an owner-only directory.
- `credential_banked/1` writes anything kept beside a banked credential.
- `daemon_credential/1` reads a credential from the daemon's credentials directory (Pi's OpenCode Go key).
- `onboard_command_flags/0` gives the flags a recovery hint adds to `tightbeam onboard`.
- `auth_event_needs_confirmation?/1` marks authentication evidence that stays ambiguous until it is confirmed.
- `account_credential_removal/0` says whether a login can be deleted as files.
- `api_key_is_plan?/0` says the harness's API key is a usage plan's login, so automatic switching includes it.
- `local_only?/0`, `rails_path/1`, `home_projected/2` and `process_identity_dir/1` describe a harness that runs as a dedicated local identity (Cursor): it runs only on the gateway's host, its hooks get the PATH its launcher needs, its projected home is prepared for that identity, and its process identity lives in its home.
- `fixed_credential_kind/0` gives the credential kind of a login that is not banked in the credential store (Antigravity's profile).
- `named_credential_provider/0` names the provider that holds credentials for endpoints the operator names (Pi's local OpenAI-compatible endpoints), so a recovery hint names the right `tightbeam onboard` command.

## Conversations

A conversation belongs to the login that created it until its first prompt; after that, every login of the harness can load it. So a session that moves to another harness gets its new conversation on the account its turns will run on: its pin there, else the serving account. Model changes, status reads, fast mode and cancels also use the session's own account.

When a harness answers that it has no such conversation, the session starts a fresh one and the waiting message runs in it once. The new conversation receives the session's recent history in the same way as after a harness move, and the chat shows a context reset marker. This covers every harness and account, including a conversation that was created and never prompted before its harness process restarted or the session changed account. Tightbeam asks the harness a second time first, because a harness process that dies while starting can give the same answer.

Each adapter recognises its own harness's answer in `conversation_missing?/1`. Every adapter must implement it, and the conformance suite checks it. Any other load failure answers `false`. On an added account, such a failure fails the turn and keeps the conversation for the next message.

When a session's conversation moves to another account, Tightbeam closes it on the engine it leaves before loading it on the new one. This is the same for `accounts use`, automatic switching, pinning and unpinning, on every harness, and for a session moved to another host. Background tasks still running in the old copy end with it. Without this, such a task could start a turn there that Tightbeam never sent, beside the session's own. An engine that is not running is not started for this. If the close fails, the message still runs on the new account, and the old copy may stay open until its engine restarts. Tightbeam records that as a `runtime_cleanup_unverified` lifecycle event with the conversation's id and the reason.

Restarting a session's engine through assignment repair (`restart` or `resume`) restarts the engine of the account holding its conversation, and retiring a session closes its conversation there. The engine keeps running while any session on that harness and host is active.

## Managing accounts

- `tightbeam accounts list` and `tightbeam accounts show <accountId>` read account status from the gateway API. Add `--json` for the response as JSON.
- `tightbeam accounts use <accountId>` selects the serving account for its harness and host. `rename`, `enable`, `disable`, `remove` and `verify` manage an individual login. Enabling an account makes it eligible for selection.
- Removing an account with its credential deleted removes the login files its harness names from that account's login home. When the vendor may keep the login outside the login home, the adapter refuses that instead of reporting a deletion it did not make: Claude Code on macOS can keep its sign-in in a Keychain entry, so removing a Claude account with its credential deleted answers `native_claude_logout_required` and keeps the account. Sign out with `claude /logout` using that login home, then remove the account without deleting its credential.
- Removing an account is refused with `account_in_use` while a harness process runs on that login, and signing the account in again stops those processes first. Pi runs a readiness process and one process per session on its shared login, and each of them counts. They run at the same time, so they do not take the one-process lock file that other logins' processes hold.
- A session uses its pin, if set, or the serving account for its harness and host. With no explicit choice and no usable shared login, the only enabled, signed-in added account becomes the serving account automatically. A working shared login remains the default. Use `accounts use` to choose a serving account explicitly.
- A host's model list comes from the shared login when it works or from the serving added account when the shared login is rejected. Where the harness has no shared login or serving account, the list can come from another enabled, signed-in added account. Sessions on an added account can start while the shared login is rejected. Starts on the shared login stay held until that login recovers.
- A login whose plan does not offer a session's model refuses that model before any work starts. The message is kept, is not retried while that login is selected, and runs as soon as a different login is selected for that harness and host.

## Capacity

Each harness adapter reads its own capacity through `capacity_usage/2`, for each account's own login home. Claude and Codex report their plan usage, and Antigravity reports its usage for the shared login and for each account. Pi does not report usage to Tightbeam, so capacity for its accounts reads `CAPACITY_UNSUPPORTED`.

A successful Antigravity capacity read verifies a shared login discovered on a host. If the host has no serving selection for Antigravity, that shared login becomes the default for unpinned sessions and is marked as serving in capacity output. This also applies to already verified shared logins with no selection.

## Automatic switching

Automatic switching is a separate per-harness setting, available for every harness. It starts off. `tightbeam config set account-switching on --harness codex` enables it for Codex. The command emits a warning to check whether your agreement with the harness provider allows switching between accounts. Use `config get account-switching` to see each harness's setting.

When the serving account runs out, sessions that are not pinned move to another enabled, signed-in account with room on the same harness and host. Each message that hit the limit is delivered there once, in the same conversation. The evidence is the same that would otherwise fence the harness: limit failures in two sessions on that account. When the adapter recognises its provider's own message for a used-up account, the first failure is enough. The harness is fenced only when no account is left. A limit on one model does not move sessions. With the setting off, sessions stay on the account that ran out.

Each harness adapter recognises its own provider's error for a used-up account in `failure_evidence/2`: Claude's plan-limit message, Codex's `usageLimitExceeded`, OpenCode Go's `GoUsageLimitError` as Pi or OpenCode reports it, and Antigravity's individual-quota notice. Every adapter must implement it, and the conformance suite checks it against the provider's error. Cursor has one login per machine, so it has no account to move to.

When no account has room and the provider's message stated a reset, the next waiting message runs as a trial at that time, on any harness. If it succeeds, the rest follow.

Claude and Codex also have a recovery check, which finds room on any account. OpenCode and Antigravity bring their own through the required `recovery_check/4` callback. OpenCode's sends one small request to the held model in a throwaway home. Antigravity's sends one small request to the held model with the held login, from a private home made the way a sandboxed agent's is: the login's sign-in and settings are copied in, nothing is copied back, and the home is removed after the check, so the check leaves no conversation in the login and cannot save a refreshed sign-in over a newer one. Like Claude's and Codex's checks, it is one headless run of the pinned CLI (`agy -p` with `--model` and `--output-format stream-json`), started only when `agy --help` lists those options; its help is read from both output streams, and an option counts whether listed with one dash (`-model`, as agy's Go option parser prints it) or two. It runs on the launch's host with the launch's environment and verified settings, which keep tool permission strict, gets no input, and is stopped at the check's deadline. The run's start event must name the held model as the model in use; a different model, or agy refusing the model as unknown (it does not fall back to another), means the route cannot be checked, and a missing or repeated start leaves the hold in place. Antigravity reports a used-up quota as an ordinary reply carrying its individual-quota notice, so that notice in the reply, or a quota error on its `AGY_ERROR` line, fails the check. Only the requested answer, from a run that used no tool and ended with one successful result, lifts the hold; anything else leaves it in place. An Antigravity account's route is checked only while that account is still enabled and signed in at the version the route recorded, as for Claude and Codex. The check can lift an Antigravity hold early; the provider's resets still lift it as they did before, at the earliest reset of any of the accounts. Pi and Cursor use their normal placement and tracked ACP recovery launch for a small request to the held model, in a separate conversation and workspace. Cursor retains its dedicated local execution identity and rails checks. Every registered adapter implements the recovery callback; cached capacity cannot establish recovery. Unlike Antigravity's preserved reset fallback, a probe-capable parked Pi route schedules a check at an assumed reset; a refused, unavailable or inconclusive check retains its hold, while fresh success permits ordinary admission. Existing supported provider-stated reset trials remain available.

If the held account no longer offers the model on its saved route, Codex checks the same account's model list and tries an offered model. Claude Code can make the check using its default model for the held login. These checks do not change the models assigned to waiting sessions. If a check fails, Tightbeam records the available provider error, including Claude's JSON result.

On macOS, the throwaway recovery probe avoids the system Keychain. Claude uses the held login through its environment authentication and a scratch configuration directory. For a Keychain-only login, the next queued turn tries the account at the provider's recorded reset. Another usage refusal reopens the hold through the normal path. Codex uses the file credential store. When every eligible login has a confirmed expiry, automatic recovery checks pause and waiting messages stay queued. Renewing or replacing the affected sign-in, or running `tightbeam harness-health-retry <incidentId>`, re-arms the check.

An account can already be out of usage when its engine starts, for example after a gateway restart. Codex's start-up check asks the model for a reply, so the provider refuses the check instead of the message. Tightbeam treats that refusal as the account's usage limit, the same as one a message hits: the limit is recorded, another account with room is used when switching allows it, and otherwise the message waits and runs when the account has usage again. It is not counted as an engine failure. On every other harness the message itself meets the limit. Claude, Cursor and Antigravity send no model request when they start. Pi sends one when hook rules are set, but from a separate process that runs no messages; a usage-limit refusal there only stops counting as an engine failure.

Switching moves between plan logins. A metered Claude or Codex API key takes no part. An OpenCode Go key is the login of a Go plan (`api_key_is_plan?/0`), so a machine's default Pi login takes part like any added account.

## Pin a session to an account

A session can be pinned to one account so that its turns run there, whatever
account serves its harness on its host. Agents use this to spread work across
accounts that have capacity.

- `tightbeam spawn --account <accountId> ...` hires a session pinned to the
  account. The account supplies the harness and host when `--harness` and
  `--host` are omitted; when they are given they must match it.
- `tightbeam tune --session <key> --account <accountId>` moves an existing
  session. Its next turn runs on the account and loads the same conversation,
  so no context is lost. `--account none` removes the pin.
- `tightbeam list` and the session status read show each session's `account`:
  the account its turns run on (`id` and `label`) and `pinned`, which is true
  when a pin chose it. Join the `id` with `tightbeam capacity` to see headroom.

A pinned session is never switched to another account automatically. Selecting
a different serving account with `accounts use`, or automatic switching after a
limit, moves unpinned sessions only. When a pinned account runs out, only the
sessions pinned to it wait: the message that hit the limit is held, and other
sessions on the harness and host keep running. The held message runs when the
account's limit clears, or on its new account as soon as the session is pinned
elsewhere. A message the pinned account refused for its model is held the same
way until the session's account changes. A pin applies while the session runs on the
account's harness and host and the account has not been removed; otherwise the
session follows the serving account.

Pinning works on every harness: Claude, Codex, Pi and Antigravity accounts can
all be added with `tightbeam onboard`.

REST and wire: the `spawn` verb and `POST /api/streams` take `account`; the
`tune` verb takes `setting: "set_account"` with `account` (an account ID or
`"none"`), and `POST /api/session-control` takes
`{"action": "set_account", "account": "<accountId>"}`.

