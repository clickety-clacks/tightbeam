# Provider capacity

The gateway's `provider_accounts_enabled` feature flag defaults to off. Users
opt in through gateway configuration.
The commands remain listed in CLI help. With the feature off, administrative
capacity reads return HTTP 503 with `CAPACITY_DISABLED`. Firehose can acknowledge
the subscription with the feature off. Watch then displays the gateway's
message from its initial cache snapshot and exits.

Capacity reads require an administrator's device credential or an organization
credential with an administrator as the read principal. With an organization
credential, use `--as-user <userId>` to select the read principal, or
`--as-process <name>` to use the default read principal. Run capacity commands
outside a session worktree so discovery selects your administrator credential.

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
cache-only reads. The relevant Firehose classes are `capacity.changed`,
`provider_account.changed`, `provider_account.removed`,
`account_serving.changed`, and `account_limit.changed`. A successful capacity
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
