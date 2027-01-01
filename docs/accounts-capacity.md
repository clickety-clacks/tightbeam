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

Rails can react to capacity crossing a threshold and to harnesses and accounts
recovering; see [Rails on capacity and recovery](capacity-recovery-rails.md).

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

Every harness adapter implements three required callbacks.
`sign_in_renewal_due/1` says when one sign-in is next due, judged from
what the adapter can see without reading token bytes, usually the
modification time of the sign-in file its harness rewrites on each renewal.
`renew_sign_in/1` renews it through the vendor's own mechanism. An adapter with
nothing to renew answers both with `{:no_renewal, reason}`, in plain words.
A third, `renews_as_account_writer?/0`, says whether that renewal must not share
the sign-in home with a running harness.
Core holds no vendor knowledge. It names the sign-in it is asking about, and the
model catalog's regular pass covers every sign-in Tightbeam holds on each host:
the shared login, renewed just before its model-list check when the adapter
says it is due, and each separate account. It asks about a sign-in at most once
an hour.

- **Codex** renews through `codex app-server` (`account/read` with
  `refreshToken`) once `auth.json` is five days old; its access token lasts
  about ten. An API key sign-in has nothing to renew.
- **Claude** renews through `tightbeam capacity-probe --renew-claude`
  (`claude plugin list`, which makes no model call) once the sign-in was last
  saved eight hours ago. On macOS Claude saves it in the Keychain when it can,
  and removes `.credentials.json` when it moves it there. Tightbeam then reads
  the Keychain entry's modification date, never the sign-in in it, and an entry
  with no file still counts as signed in. If the sign-in service refuses the
  renewal, Claude signs itself out; the gateway log then says "did not renew it"
  and "Claude renewal: signed out".
- **Antigravity** has no renew-only command. Its CLI refreshes and saves its
  Google sign-in on any authenticated call, so it runs `agy usage` once the
  sign-in file is a day old. That file is in the login home of a sign-in made
  through Tightbeam, or in the native profile otherwise. This needs `agy`
  1.5.22, the version Tightbeam installs; 1.5.21, which it used to install on
  macOS, has no `usage` command. A host still on 1.5.21 keeps launching, but its
  sign-in is not renewed (the gateway log says "did not renew it") and its
  capacity cannot be read. Upgrading or restarting Tightbeam does not replace
  `agy`. The next `tightbeam onboard antigravity` for that host does, as does
  running `tightbeam setup` again on it with
  `TIGHTBEAM_ANTIGRAVITY_INTERACTIVE=true` in its environment. If you set
  `TIGHTBEAM_ANTIGRAVITY_CLI`, replace that binary yourself.
- **Pi and Cursor** sign in with API keys (Pi: OpenCode Go and local
  providers), which do not expire, and answer `no_renewal`. OpenCode uses
  API keys only and answers the same.

Codex and Claude renewals run as the sign-in home's account writer: they are
refused while the harness runs in that home, which renews its own sign-in, and
the harness does not start there until they finish. With the flag on this holds
with provider accounts off too. Renewal adds no such lock to the other
harnesses' launches, so Pi can run one process per session in its one home. An
interrupted renewal's lease is settled when the harness next starts or is next
renewed; a gateway started with both settings off before then refuses to boot
and says so. To settle it, start with renewal on and run a turn on that harness;
starting alone does not.

A sign-in that the harness renewed, or that a provider answered a usage read
with, works. With the flag on, Tightbeam then clears the marks that recorded
it as rejected, without a new sign-in:

- the provider account's `needs_sign_in` / `rejected_by_provider` state, back
  to `signed_in`, for the same sign-in only. A parked route is then probed, as
  after a sign-in, and a later rejection of that sign-in is recorded again;
- the terminal mark in the shared login's credential metadata, which is where a
  rejection is recorded with provider accounts off;
- a terminal credential incident on that host and harness. That host gets no
  model-list checks, so its harness is still asked for a renewal, and
  Tightbeam files the same `credential-present` fact a completed
  `tightbeam onboard` files. The incident's own recovery reruns the model list
  and resolves the incident only if the list is served.

- **Claude and Codex** read their OAuth usage windows.
- **Antigravity** reads `agy usage --json` on each host whose native profile is
  provisioned. The gateway registers that host's shared login as the account
  labelled `default`, so it appears in `tightbeam accounts list` and
  `tightbeam capacity`. Each quota bucket becomes a window scoped to its model
  group, with percent used, window length and reset time. A bucket that does
  not decode, or repeats a bucket already read, is left out with an
  `ANTIGRAVITY_USAGE_WINDOW_OMITTED` diagnostic and the other windows are
  kept. Registration adds an account for capacity only; it does not change
  where turns run. The login state starts as `unknown`, and agents can already
  run on the login. The first read that answers marks it `signed_in`; a usage
  hold on Antigravity keeps its reset time. A read
  reports `CREDENTIAL_MISSING` while the profile still needs `agy` sign-in.
  Registration runs when the gateway starts and again on each capacity refresh
  cycle, so a host registered or provisioned later appears without a restart.
- **Pi, Cursor and OpenCode** have no subscription quota to report.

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

## Verified account membership

Authenticated `GET /api/accounts/verified-groups` uses the existing account-read
credentials and `provider_accounts_enabled` capability. It covers the same non-removed subscription registrations as the capacity join;
API-key registrations are outside that set. It is a read-only
snapshot with `groups`, `unverifiedRegistrationIds`, and `membershipComplete`.
Each group contains an opaque `id`, `registrationIds`, and an `evidence` list
containing `provider_verified`, `operator_verified`, or both. Registration IDs
join the capacity cache's `accountId`; keep this join on the integration server.
Do not forward these IDs or internal provider identities to a browser.

Unresolved registrations receive no group ID. Do not display a total account
count while `membershipComplete` is false. Labels, quota values, plans, and reset
times do not establish identity. Existing retained identity keys are not migrated
into verified evidence. A successful fresh provider identity observation is
required and it must distinguish a provider account across users and workspaces.
The established Codex helper currently supplies only a workspace-scoped key;
that does not identify a user within the workspace, so it remains unresolved.
Claude and Antigravity likewise do not supply account-scoped evidence. Current
adapters therefore require explicit operator verification for this projection.
The legacy sign-in key remains in use by existing sign-in checks, but is never
upgraded into positive account membership. A future account-scoped observation
must establish the user/account and workspace together through a supported
provider path; this change adds no credential reader.

The existing Codex capacity probe already calls `account/read` in its managed
login home. In the inspected 0.179/0.180 protocol, `userId` is optional and
`workspaceRouting` is optional and experimental. The probe's current initialize
request does not opt into experimental capability, and the separate adapter
renewal path discards the account response. A supported normal response carrying
both stable identities for the same current login has not been established.
The presence of those protocol fields is not automatic verification support;
this implementation does not combine a partial response with a retained legacy
key or a separate login observation. Explicit operator confirmation remains the
available path for unresolved registrations. Membership is independent of temporary availability: a rejected or expired
login retains established membership while it is still the same committed login.
Evidence is tied to the committed login: replacements and removals performed
through Tightbeam invalidate membership. Tightbeam does not observe sign-ins or
credential replacements performed outside its managed lifecycle. Such changes
do not advance the stored login timestamp or automatically invalidate operator
membership; the operator must withdraw the old confirmation or explicitly
re-confirm the current login. This applies to both null-baseline discovered
logins and logins previously signed in through Tightbeam.

Read membership and capacity on initial connection, subscription readiness,
reconnect, and reload-required. Re-read membership with capacity refreshes after
`capacity.changed`. That event does not cover every membership change: integrations
must also offer an independent membership readback, for example a refresh action
that fetches both snapshots, including after an operator confirmation or withdrawal.
Select the newest valid capacity sample in each verified group and keep that
sample's windows and resets together. A later rejected sample does not replace it.

### Operator confirmation

`POST /api/accounts/verification` is separate from the consumer read. It accepts
existing admin device authentication or organization CLI authentication (optionally
with the existing `asUser` query). Session credentials and non-admin users cannot
make human verification claims. This route does not inspect credentials.

To confirm membership send `action: "confirm"`, `confirmation: "same_account"`,
and `members`, a list of objects containing `registrationId` and the expected
`signedInAt` from the authorized accounts read. A discovered working default
login can have a null `signedInAt`: echo that explicit null to bind the operator
assertion to that registered login until a managed replacement/publication.
Replacement pending withdraws its assertions even if replacement later fails. Confirm a separate account using
`confirmation: "standalone"` and exactly one member. The operator must verify
these are the current logins before sending the request. A changed or unavailable
login returns HTTP 409. Success returns an opaque `attestationId`.

A new confirmation supersedes every prior assertion touching any supplied member,
including all members of those older assertions. Correct a mistaken group by
confirming the intended membership again; explicitly confirm any resulting
standalone account separately. Withdraw a confirmation with `action: "withdraw"`
and its `attestationId`. Assertions durably record the resolved admin principal and time. With an
organization credential and no `asUser`, that is the gateway's default read
principal (its first admin, or `org`), which does not identify the human who
verified the membership. An admin device or an explicit admin `asUser` selects
the attributed user under the existing authority.
Conflicting provider identities or different providers cannot be merged.
A standalone assertion is an explicit separation claim: it cannot be confirmed
for a registration with a known provider alias, and it stops contributing
operator evidence if a later provider observation establishes an alias. Later
conflicting provider evidence invalidates the whole affected operator assertion.
Read back the snapshot after every change. No real operator membership is enrolled
automatically, and source support does not establish installed readiness.

### CLI integration and membership invalidations

The supported integration commands use the same credential discovery and default
read principal as existing account/capacity reads. From the integration server's
clean working directory, using its existing gateway credential:

```sh
tightbeam accounts verified-groups --json --as-process capacity-integration
tightbeam capacity watch --json --include-membership-changes --as-process capacity-integration
```

The process name is synthetic; use the integration's existing process name.
`--as-process` does not select another user or grant new authority. The first
command emits exactly the verified-groups snapshot described above. The operator
POST is a separate human verification workflow and is not used by these reads.

The optional watch flag subscribes to both `capacity.changed` and
`accounts.verified_groups.changed` using the existing administrator-authenticated
Firehose connection. The membership notice is a source invalidation with empty
refs and no identity payload. It is queued on the committing transaction and
published only after commit when the membership projection changes: registration
addition/removal, login replacement or fresh evidence, or operator confirmation,
correction or withdrawal. Unchanged projections produce no notice.

After subscription readiness and on either class, the watcher emits a complete
capacity snapshot as one NDJSON line, with additive bound-sample revision data.
The opt-in uses `refresh=cache&verifiedAllowance=true` to suppress samples without
matching verified allowance proof; default watch uses `refresh=cache`.
The integration re-reads verified groups after each line, including lines whose
usage values are unchanged. Reconnect, a sequence gap, or `reload_required`
resubscribes first and then emits a fresh cache snapshot. Membership-enabled
subscriptions are global, including when an account read filter is specified;
any invalidation refreshes that requested cache. The unfiltered bulk command
above is the integration's normal path. Without the flag, watch keeps its
existing capacity-only subscription, filtering, output and behavior.

### Allowance revisions and native cache selection

The verified-groups response adds `allowanceRevisions`, an object keyed by
verified registration ID with an opaque binding revision. A verified capacity
sample adds `allowanceRevision`. Compare these for equality before joining a
sample to current membership, including a frame emitted before a subsequent
membership read. Missing or unequal revisions make that sample unavailable.
Revisions stay stable for an unchanged binding, rotate on a binding switch,
and rotate again when switching back. They identify neither a provider nor a
plan and are not group IDs. Keep both fields on the integration server.

The opt-in membership watcher reads the native cache projection using
`refresh=cache&verifiedAllowance=true`. This returns null samples and no retained
summary values when the sample lacks the current verified binding revision.
Ordinary read/watch projection remains available without that selector and
preserves ordinary observations at an unchanged binding. Observed binding changes
invalidate the shared per-registration observations, history and selection
windows regardless of which projection reads them. Binding
changes rotate the revision and clear retained observations/history and selection
windows in the same transaction, before publishing the membership event.
Collection captures the binding before reading and rejects obsolete in-flight
results. A failed current reading cannot revive a previous allowance's sample;
a failure within an unchanged allowance retains its last valid sample.

This is correlation infrastructure, not proof of a provider allowance. No new
provider claims, operator enrollment or automatic allowance coverage is added.
Legacy/unbound samples are not promoted into native eligible samples. The app
must apply revision equality on readiness, membership-only updates, reconnect,
sequence gaps and reload readback before its existing newest-valid selection.

Native eligibility additionally requires explicit internal allowance-scoped
observation evidence matching the captured binding. Membership or a successful
context-only capacity read alone does not provide this evidence. Current provider
adapters supply no such allowance proof. The binding row retains its last proven
native sample separately: unverified successful ordinary reads remain available
on the ordinary projection but cannot overwrite this retained native sample.
Failures also retain it while the binding is unchanged. No operator action or
legacy sample silently becomes allowance-scoped reading evidence.
