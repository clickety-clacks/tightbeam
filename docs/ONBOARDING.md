# Onboarding credentials — ceremonies, kinds, and liveness

Getting a harness logged in on a host. This is a SEPARATE activity from the
smoke run: `docs/SMOKE.md` assumes every harness it exercises is already
installed and logged in, and fails fast pointing here when one is not.

Harness CLIs are the operator's to install; Tight Beam installs its own
plumbing (adapters, CLI, base dir) and never the vendors' software. Install the
binary first (`docs/SATELLITE.md`), then onboard it here.

GitHub is a separate host capability, not a model-provider credential. Its
project-auth contract is specified in `docs/GITHUB-AUTH.md`; the important rule
is the same operational shape: prove the host can authenticate, or refuse with a
repair. Do not paste a PAT into an agent.

## The two kinds

A host holds ONE credential per provider, of either kind, and it is host-local
config: a satellite may run claude on an API key while the gateway runs it on a
subscription. Each session reports its own as `display.credentialKind`
(`"apiKey" | "subscription" | "none"`).

    # subscription (interactive ceremony — a human at a browser)
    tightbeam onboard anthropic --as-user <userId>
    tightbeam onboard openai    --as-user <userId>

    # API key (non-interactive; the key is read from stdin and never leaves the host)
    printenv ANTHROPIC_API_KEY | tightbeam onboard anthropic --api-key --as-user <userId>
    printenv OPENAI_API_KEY    | tightbeam onboard openai    --api-key --as-user <userId>
    printenv CURSOR_API_KEY    | tightbeam onboard cursor    --api-key --as-user <userId>
    printenv OPENCODE_API_KEY  | tightbeam onboard opencode-go --api-key --as-user <userId>

After `tightbeam setup`, your `<userId>` is your login name on this computer.

Cursor is API-key-only in Tightbeam. There is no subscription login; the CLI
requires `--api-key` and reads the key from stdin. At launch the harness injects
`CURSOR_API_KEY` with `AGENT_CLI_CREDENTIAL_STORE=memory` — the uniform
file-backed-cred + env-injection model. Cursor placement is gateway-local only;
see `priv/skills/tightbeam-harnesses/SKILL.md`.

`--api-key` will not read from a terminal — a key typed at a prompt lands in
shell scrollback.

A key the provider refuses is never echoed back. The error gives the HTTP
status and what it means in Tightbeam's own words, not the provider's response
body, which can quote the key. Input that no HTTP header can carry, such as a
multi-line JSON file piped in place of the key, is refused as an invalid API key
format before any request is made, again without quoting it.

### The pinned Cursor bundle is an obtainable operand

Cursor support is pinned to one `cursor-agent` version, `2026.12.23-045d656`,
verified by SHA-256 at every launch (`Tightbeam.Harness.Cursor`). The
`cursor-agent` launcher script is byte-identical on all four published
platform archives (`db784642…`); `index.js` is platform-specific, so its pin
is a per-platform table (all four verified against the published archives):

| platform | `index.js` SHA-256 |
| --- | --- |
| darwin/arm64 | `25b6dba7de968ab0f514622c7f90a563771fa4a5c483f3b35c5006826bcdd2b6` |
| darwin/x64 | `63ff0cf609ee45fd6a8d91e886614e874f04120119417b13c120e30c1e57423f` |
| linux/x64 | `e1a62726c790ebf43aa8d64cb4b22c6b119794c47925e4a27458fa97f1f06b26` |
| linux/arm64 | `854be0487f4d151a4f8a32710d68678f5f58994bdb82eb6c4f515e6ad89d54ab` |

Nothing is vendored or patched: each bundle is Cursor's own published archive,
at the URL shape its installer script downloads from, and every version stays
published:

    https://downloads.cursor.com/lab/2026.12.23-045d656/<darwin|linux>/<x64|arm64>/agent-cli-package.tar.gz

Each archive's `dist-package/` is byte-identical to its platform's pinned
bundle, and the printed admin block resolves the host's platform so the URL
and the digest it checks always belong together. `tightbeam onboard
cursor` prints the exact admin block for the dedicated execution account: an
unprivileged download and extraction into a temp dir, `shasum -a 256 -c`
(`sha256sum -c` on Linux) against both digests, and only on a pass the root
extraction into the execution account's home (`--no-same-owner
--no-same-permissions`). Provisioning a host therefore never depends on the
operator having that version installed, and wrong bytes are refused before
they reach the execution account — and again at every launch.

### Daemon-owned OpenCode Go credentials

For a daemon that cannot read a login keychain, a human can seed OpenCode Go
once without passing the key through an agent or CLI request:

1. Create an owner-private directory with mode `0700`.
2. Use a human-controlled credential tool to write the key to
   `opencode-go-api-key` in that directory.
3. Set the file mode to `0600` or `0400`.
4. Set `TIGHTBEAM_CREDENTIALS_DIRECTORY` on the gateway service to the absolute
   directory path. On a systemd unit, set
   `LoadCredential=opencode-go-api-key:<abs-source>` instead — systemd populates
   `$CREDENTIALS_DIRECTORY/opencode-go-api-key`, the fixed name the daemon reads.
5. Run `tightbeam onboard opencode-go --daemon-credential --as-user <userId>`.

The daemon refuses relative directories, symlinks, non-regular files,
group/world permissions, remote-host delivery, and providers other than
OpenCode Go. The source file remains in place for later daemon restarts. The
request and response carry only the source name and an onboarding lease. Run a
real Pi turn after onboarding to prove provider liveness.

Both paths validate against the provider BEFORE banking. A rejection names the
provider, the host and the kind, and leaves the existing credential untouched.
An `onboarded` result from the CLI is therefore a claim about the ceremony, not
proof the credential works; prove liveness separately (below) before trusting
it.

OpenCode Go is API-key-only in Tightbeam. A subscription begin is refused
before a lease opens.

## The definition of interactive onboarding

Interactive onboarding is not complete until the operator holds the sign-in URL
and the one-time code. The loop runs through the operator: the operator opens the
URL, approves in a browser, and the ceremony banks the credential. No code in the
operator's hands means the operator cannot finish. So the onboarding is not done.
Every `tightbeam onboard <provider>` means this full loop, not just the command
returning.

The ceremony delivers the URL and code so an operator who cannot see its terminal
still receives them — a session-run install over a private pty is the case this
protects. It emits the deliverable three ways:

- a **wake** to the owner user, carrying the URL and code. This is the durable
  record and the notification in one.
- a **0600 delivery file**, `<base_dir>/onboarding/onboard-delivery-<provider>-<ms>.json`.
  This is a local copy a courier can read.
- a **structured line** on stdout (`{"onboardingDelivery": …}`) for a relay to parse,
  when stdout is not a terminal. On a terminal, a relay reads the vendor's own link and
  code from the screen, or the delivery file.

The one-time code is not a credential. It is a short-lived pairing code that expires
in minutes. If the gateway does not name the owner (an older gateway, or a caller
with no owner), the ceremony still writes the file and, when stdout is not a
terminal, the structured line, and it records that no wake was sent. It degrades loudly, never silently.

## Running an interactive ceremony

Run it ON the host whose credential it banks. Credentials never transit between
machines. On a satellite, the gateway-provisioned `<base_dir>/gateway.json`
supplies both the endpoint and the host's registered name — no operator env is
needed.

The ceremony is a three-phase conversation with the gateway, holding a lease
keyed `{host, provider}`. Distinct hosts hold independent leases, so ceremonies
on different machines may run concurrently; a second ceremony for the same
provider on the same host supersedes the first.

**Budget the human, not the lease.** The onboarding lease is 30 minutes
(`onboarding_lease_ms`), but a provider authorization code expires in roughly
ten and cannot be reused. The real deadline is the code's life. Do not arm a
ceremony unless someone is ready to complete it within a few minutes.

**Driving the Claude ceremony non-interactively:** feed the browser's code
and a newline to the waiting process on stdin. Claude Code reads the line
directly, so a terminal is optional.

**Ctrl-C ends a ceremony on every harness.** At a terminal, the vendor's sign-in
runs on a private one and Tightbeam passes your typing through, so a sign-in that
ignores Ctrl-C cannot keep going. Its processes are stopped and the lease is
released. Nothing is signed in, and a login that was already there stays.

**An abandoned ceremony reaps itself.** After 1800s the watchdog terminates the
harness CLI and its whole process group — including children in their own
process groups — names what it killed, and leaves the harness-home credential
untouched. It does not write a failure log on that path; the watchdog line in
the gateway log is the record.

**Scanning a ceremony's working directory for leaked secrets: match regular
files only** (`find … -type f`, or exclude non-regular files). A ceremony's
workdir contains the FIFO carrying its stdin, and `grep` on a named pipe blocks
forever waiting for a writer — the scan hangs on its own artifact and looks like
a wedged host.

## Proving a credential is LIVE

Claude subscription readiness uses the configured login and does not need an
API model catalog. A turn through Claude Code establishes provider acceptance.
Where no provider listing can be read, `tightbeam list` offers that host the
known models list; a model id outside it still goes to the harness.
Claude Code manages authentication and renewal for its own config directory.

Other credentials can use the direct probes below. Choose the route by the
recorded credential kind.

- **claude, api key**: `GET https://api.anthropic.com/v1/models?limit=1`
  with the `x-api-key` header.
- **codex, subscription**: `GET https://chatgpt.com/backend-api/wham/accounts/check`
  with the host-local ChatGPT grant and account header. The platform route
  refuses this grant (403, missing scope `api.model.read`).
- **codex, api key**: `GET https://api.openai.com/v1/models` with the key from
  `auth.json`'s own `OPENAI_API_KEY` field.
- **pi, OpenCode Go API key**: a minimum-size Responses request for
  `gpt-5.6-luna`, using Pi's request headers and the key from Pi-native
  `auth.json`. Catalog membership is not liveness; the provider may refuse an
  individual listed model.

Result map, pinned: `:live` → PASS; `{:dead, reason}` → FAIL;
`{:unknown, reason}` → INCOMPLETE, never PASS. A host whose store records NO
kind is a FAIL with its own remedy — re-run onboarding so the metadata records
one.

Login status and file presence are not liveness.

### Check observed authentication failure before a release

Run these checks when model-catalog or credential-home code changes. They use
fixture credentials and never contact a provider.

0. Complete the [development setup](DEVELOPMENT.md#from-source) through
   the release CLI build.

   PASS: every prerequisite command exits zero, including `mix deps.get` and
   `cargo build --release --manifest-path cli/Cargo.toml`.

1. Run the public-route end-to-end check:

   ~~~sh
   sh scripts/verify_mix.sh test/model_catalog_rotation_e2e_test.exs
   ~~~

   PASS: the public route reads the current authoritative-home credential,
   not the stale legacy file. It returns the model without importing or
   changing either file. This case is not a provider-401 replay test.

2. Run the feature matrix:

   ~~~sh
   sh scripts/verify_mix.sh test/model_catalog_test.exs
   ~~~

   PASS: local and remote API-key catalog requests surface 401 once without
   changing the key. Subscription catalog retirement makes no provider request.

3. Record every prerequisite and test command exit, plus both test counts. A
   skipped negative row is not a pass. Do not use a real credential to satisfy
   either check.

## Where a credential lives

The credential belongs to its account's harness home on the owning host:

- Codex uses `auth.json` in its home.
- Claude uses `.credentials.json` or a macOS Keychain entry scoped to its
  config directory. The config directory used during sign-in is kept after
  onboarding so the same Keychain entry remains available.
- Pi uses `auth.json` in its home.
- OpenCode has no credential of its own. At each launch the host's launcher reads
  the API keys above and the local providers, and writes OpenCode's private
  configuration and `data/opencode/auth.json` (mode 0600) in its home. It never
  writes to another harness's file, and skips a subscription sign-in. No key
  passes through the gateway.
- kind metadata: `homes/<machine>/<harness>/.tightbeam/credential.json` with
  `"onboarded": true` AND `"kind": "subscription" | "api_key"`.

Record the KIND during onboarding; do not infer it from a filename or secret.
Current legacy metadata handling retains its historical subscription default
when the recorded kind is absent. That compatibility is not permission to omit
the kind from a new onboarding record. Claude Code and Codex own the
subscription sign-in and renewal in their respective homes. For a Claude
API key, `.credentials.json` holds the bare secret, which is still injected
through `ANTHROPIC_API_KEY`. The filename is NOT evidence of the kind.

File-backed credentials require a file in the account's home. Claude's native
sign-in checks its own auth status before a new home becomes current. A provider
401 remains the evidence that an active login was rejected.

A Codex subscription's access token ages out on a host where no Codex ran to
renew it, and the account model list answers that with a 401 too. On that 401
the model-list check asks Codex to renew its own login (`codex app-server`,
`account/read` with `refreshToken`) in its home on the owning host and reads
the list once more. Only a 401 after that renewal attempt is the rejection. A
renewal that could not run leaves the login as it was, and the next model-list
check tries again.

Pi's backing file is its native provider map:
`{"opencode-go":{"type":"api_key","key":"…"}}`. Tightbeam refuses any
other shape before banking it and keeps the file at mode 0600.

`tightbeam onboard <provider>` on the host is the only sanctioned path. There is
no credential-import verb, and copying a credential between machines is never
correct.

## Rechecking an existing Claude or Codex login

The authenticated `onboard` API accepts `{"provider":"anthropic","phase":"recheck"}`
or `{"provider":"openai","phase":"recheck"}` (with an optional `machine`) to
verify the existing banked credential without signing in again. This uses a
read-only provider request, without launching an adapter or refreshing or replacing the credential. Subscription logins use the
OAuth profile endpoint for Claude and the existing account probe for Codex;
API keys use their provider's models endpoint.

A successful check returns `{"ok":true,"provider":"anthropic","status":"verified"}`
(or `"provider":"openai"` for Codex) and clears a stale `present_but_unverified`
marker. A rejected credential stays unverified with its failure visible. An unavailable provider also leaves it
unverified so a later attempt can retry. Admission automatically rechecks this
marker on the next credential check for a spawn or turn; ordinary status reads
remain read-only. An expired subscription access token, or missing expiry
evidence, does not declare the login rejected. If a refresh token is present,
admission proceeds so the harness can renew it; the recheck API returns
`"status":"refresh_required"`. The marker stays visible until a later successful
recheck clears it. Without a refresh token, verification remains unavailable. A missing credential
still requires onboarding.

## Prerequisites and how they fail

The harness CLI must be on the PATH of whoever actually invokes it, and that
differs by role:

- **On a satellite** — the PATH a NON-INTERACTIVE ssh session sees. A binary
  reachable only through a login shell profile does not count. This is what the
  assimilate probe and a remote ceremony judge.
- **On the gateway host** — the PATH the gateway SERVICE runs with (its unit's
  `Environment=PATH`). Adapters are children of the gateway, so they inherit it.
  A gateway-host binary can be absent from the non-interactive ssh PATH and
  still be perfectly reachable by every adapter.

A missing binary is refused by name, with the PATH that was searched printed
alongside.

Two ways an install can succeed and still be invisible:

- **asdf-managed node**: `npm i -g <pkg>` exits 0 but the shim is not created
  until an explicit `asdf reshim nodejs`.
- **non-asdf node** (e.g. `/usr/local/lib/nodejs/*/bin`): npm's global bin
  directory is not on the non-interactive PATH at all, and `/usr/local/bin` is
  usually root-owned. Symlink the binary into a directory that IS on that PATH.

"npm install exited 0" never implies the probe can see it. Verify with
`ssh <host> <binary> --version` — non-interactive, which is the thing being
tested.

## Unverified cells

State these in any report that touches an api-key host, rather than letting a
green scorecard imply more than it proved:

| cell | status |
|---|---|
| anthropic `x-api-key` header shape | recorded live — a 401 to an invalid key names the header |
| openai platform route accepts api keys | recorded live — 401 `invalid_api_key`, where a subscription token gets 403 naming the missing scope `api.model.read` |
| a valid key returns 200 on either route | one-shot capture; see `priv/credential_live/CAPTURE-LEDGER.md` |
| openai `/v1/models` response SHAPE | same capture — it drives `derive_platform_entries/1` in `harness/codex.ex` |
| OpenCode Go `gpt-5.6-luna` Pi-shaped request | recorded live — HTTP 200 and Pi `stop_reason=stop` |
| codex-acp / claude-agent-acp run a turn on api-key auth | **NOT VERIFIED, not budgeted.** Expected, not observed. |
| pi-acp runs a turn through Tightbeam with OpenCode Go | recorded live — isolated spawn, Luna response, and pre-exec Bash denial |

The last row is the one to say out loud. Everything above it is about reaching
the vendor; that row is about the harness actually working.
