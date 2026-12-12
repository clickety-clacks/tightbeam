# Provider accounts

Provider accounts are opt-in. Set `TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED=1` on the gateway to allow multi-account operations.

- `tightbeam onboard openai --account new --label "Second Codex login"` adds a subscription login. Use the account ID in place of `new` to sign in again to that slot.
- `tightbeam accounts list` and `tightbeam accounts show <accountId>` read account status from the gateway API. Add `--json` for the response as JSON.
- `tightbeam accounts use <accountId>` selects the serving account for its harness and host. `rename`, `enable`, `disable`, `remove` and `verify` manage an individual login. Enabling an account makes it eligible for selection.
- A login whose plan does not offer a session's model refuses that model before any work starts. The message is kept, is not retried while that login is selected, and runs as soon as a different login is selected for that harness and host.

Automatic switching is a separate per-harness setting. It starts off. `tightbeam config set account-switching on --harness codex` enables it for Codex when switching support is available. The command emits a warning to check whether your agreement with the harness provider allows switching between accounts. Use `config get account-switching` to see both settings.
