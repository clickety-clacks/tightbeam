# Provider accounts

Provider accounts are opt-in. Set `TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED=1` on the gateway to allow multi-account operations.

- `tightbeam onboard openai --account new --label "Second Codex login"` adds a subscription login. Use the account ID in place of `new` to sign in again to that slot.
- `tightbeam accounts list` and `tightbeam accounts show <accountId>` read account status from the gateway API. Add `--json` for the response as JSON.
- `tightbeam accounts use <accountId>` selects the serving account for its harness and host. `rename`, `enable`, `disable`, `remove` and `verify` manage an individual login. Enabling an account makes it eligible for selection.
- A login whose plan does not offer a session's model refuses that model before any work starts. The message is kept, is not retried while that login is selected, and runs as soon as a different login is selected for that harness and host.

Automatic switching is a separate per-harness setting. It starts off. `tightbeam config set account-switching on --harness codex` enables it for Codex when switching support is available. The command emits a warning to check whether your agreement with the harness provider allows switching between accounts. Use `config get account-switching` to see both settings.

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

Pinning works for any harness whose adapter has provider accounts on the host.
Today Claude and Codex logins can be added with `tightbeam onboard`.

REST and wire: the `spawn` verb and `POST /api/streams` take `account`; the
`tune` verb takes `setting: "set_account"` with `account` (an account ID or
`"none"`), and `POST /api/session-control` takes
`{"action": "set_account", "account": "<accountId>"}`.

