# Provider capacity

The gateway's `provider_accounts_enabled` feature flag defaults to off. Users
opt in through gateway configuration.
The commands remain listed in CLI help. With the feature off, authenticated
capacity reads return HTTP 503 with `CAPACITY_DISABLED`. Firehose can acknowledge
the subscription with the feature off. Watch then displays the gateway's
message from its initial cache snapshot and exits.

Authenticated sessions can read provider accounts and capacity using the
`.tightbeam-session` discovered from their worktree. Device and organization
credentials can also read these resources. With an organization credential,
use `--as-user <userId>` to select the read principal, or `--as-process <name>`
to use the default read principal.

## Read capacity

```sh
tightbeam capacity
tightbeam capacity show --account acct_example --refresh
tightbeam capacity history --account acct_example
tightbeam capacity forecast
tightbeam capacity forecast --account acct_example
tightbeam capacity health
tightbeam capacity watch --account acct_example
```

- `show` reports quota windows and resets, headroom, freshness, plan and
  subscription status. `--refresh` waits for an updated reading, subject to
  provider availability and rate limits. Usage reads spend no inference.
- `history` shows recent samples for one account. The API keeps up to seven
  days in five-minute buckets.
- `forecast` estimates exhaustion from recent usage and shows pools for
  comparable windows. A pool counts a known shared provider identity once.
  Estimates depend on available history and current workload.
- `health` summarizes provider CLI availability and login state.
- `watch` prints the initial visible snapshot and updates as capacity changes.
  It re-subscribes and rebuilds from REST after a disconnect.

Use `--json` for the REST response, including nulls and unknown reasons.
`watch --json` writes one complete snapshot per line. Timestamps in the API
are Unix epoch milliseconds. An unavailable reading may retain a stale sample
with a reason. A missing usage percent or reset remains unknown. A forecast
failure leaves usage readable.

## Which harnesses report usage

Each harness adapter supplies its own usage reading through the
`Tightbeam.Harness` behaviour, so capacity tracking never lists harnesses or
providers itself. A harness implements:

- `capacity_reporting?/0`: whether it reports quota usage. `capacity health`
  lists the harnesses that do.
- `capacity_usage/2`: read one account's usage, as the normalized sample every
  harness shares, or return `{:unsupported, reason}`. An account whose harness
  has no usage reports the error `CAPACITY_UNSUPPORTED` (HTTP 501 on a single
  account read) instead of being left out.

Optional callbacks cover a command that renews an expired credential after a
read (`capacity_credential_renewal/2`, `capacity_renewal_diagnostics/0`),
whether the harness command is present (`capacity_cli_available?/0`) and a
shared login the harness already holds on a host (`capacity_shared_account/1`).

## Renewing sign-ins before they expire

Behind `TIGHTBEAM_SIGN_IN_RENEWAL` (off by default; see the
[feature-flag register](feature-flags.md)). A harness renews its own sign-in
only while it runs, so a host where it sits idle can outlive its access token
and be reported as needing a new sign-in. With the flag on, Tightbeam asks the
harness to renew the sign-in before that happens.

A harness offers this through the optional `sign_in_renewal/1` callback: the
sign-in file the harness rewrites on each renewal, how old that file may grow,
and how to ask the harness for a renewal through its own supported path.
Tightbeam reads only the file's modification time, never its contents. The
model catalog's regular pass on each host asks for the renewal just before its
model-list check once the file is old enough. A request that does not renew the
sign-in is asked for again on the hour.

- **Codex** renews through `codex app-server` (`account/read` with
  `refreshToken`) once `auth.json` is five days old; its access token lasts
  about ten.
- **Claude** renews through `tightbeam capacity-probe --renew-claude`
  (`claude auth status`) once `.credentials.json` is eight hours old. That
  command runs only as the home's account writer, so Claude is renewed only
  with provider accounts on.
- **Cursor and Pi** sign in with API keys, which do not expire this way.
  **Antigravity** keeps a native Google sign-in in its own profile, and no
  supported way to ask its CLI for a renewal is known. None of them offers a
  plan.

A host under a terminal credential incident (the model list was refused and
the sign-in recorded as rejected) gets no model-list checks. With the flag on,
Tightbeam still asks its harness for a renewal. When the harness renews the
sign-in, and also when a usage read for that host's shared login succeeds,
Tightbeam files the same `credential-present` fact a completed
`tightbeam onboard` files. The incident's own recovery then reruns the model
list and clears the mark if the list is served, so no new sign-in is needed.

- **Claude and Codex** read their OAuth usage windows.
- **Antigravity** reads `agy usage --json` on each host whose native profile is
  provisioned. The gateway registers that host's shared login as the account
  labelled `default`, so it appears in `tightbeam accounts list` and
  `tightbeam capacity`. Each quota bucket becomes a window scoped to its model
  group, with percent used, window length and reset time. A bucket that does
  not decode, or repeats a bucket already read, is left out with an
  `ANTIGRAVITY_USAGE_WINDOW_OMITTED` diagnostic and the other windows are
  kept. Registration adds an account for capacity only; it does not change
  where turns run. The login state starts as `unknown` and the read reports
  `CREDENTIAL_MISSING` while the profile still needs `agy` sign-in.
  Registration runs when the gateway starts and again on each capacity refresh
  cycle, so a host registered or provisioned later appears without a restart.
- **Pi and Cursor** have no subscription quota to report.

## Connect an API client

Use the gateway's bearer authentication and normal resource visibility rules.

| Request | Projection |
| --- | --- |
| `GET /api/capacity` | Visible usage results |
| `GET /api/capacity/:accountId` | Usage for one account |
| `GET /api/capacity/:accountId/history` | Usage history |
| `GET /api/capacity/forecast` | Account forecasts and comparable pools |
| `GET /api/capacity/:accountId/forecast` | Forecast for one account |
| `GET /api/capacity/health` | Provider CLI availability and account counts |

Usage routes accept `refresh=wait` for a bounded wait and
`refresh=background` for a read that can return a retained sample. Requests
respect provider rate-limit holds. Use `refresh=cache` to read the stored
projection without starting or waiting for a provider read. Cache-only reads
return an empty results list when no accounts are visible and a result with
`sample: null` when a visible account has no reading. A missing or invisible
account returns HTTP 404.

For live capacity, authenticate to [Firehose](firehose.md), subscribe, and
wait for `subscription_ready` before reading a `refresh=cache` REST snapshot.
Queue invalidations received during the snapshot and reconcile them with more
cache-only reads. Subscribe to `capacity.changed`. A successful capacity
read can advance the observation timestamp while usage percentages stay the
same.

After a disconnect or `reload_required`, establish a new subscription and
rebuild the snapshot. Firehose delivers live events for the current
subscription.

## Using Lachesis alongside Tightbeam

Use a fresh sign-in through Tightbeam for each login you add. Tightbeam and
Lachesis keep separate login homes and usage history. Forecasts start building
from Tightbeam's own samples. The Tightbeam serving account reflects gateway
routing for its host and harness. A desktop app can have a different selected
login.
