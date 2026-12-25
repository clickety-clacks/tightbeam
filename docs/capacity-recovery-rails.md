# Rails on capacity and recovery

An organization can hang its own rails (row reactions, `[[reaction]]` tables)
off three events: an account's remaining capacity crossing a threshold the
rail states, a harness recovering, and an account recovering. A typical use is
moving agents to another harness when one runs low, and having an agent move
them back when it recovers.

Tightbeam ships no rail on these events. Copy one of the examples in
`docs/saved-rules` into your identity repository's `rules/` directory (or a
kungfu bundle's `rules/` directory), set its thresholds and recipients, and
publish it:

- `capacity-low.toml`: one rail that tells a named session when remaining
  capacity drops to 20% or below, and another that tells the account owner's
  Main when it drops to 5% or below.
- `capacity-replenished.toml`: tells the account owner's Main when remaining
  capacity rises back to 50% or above, for example when the window resets.
- `harness-recovered.toml`: tells the owner's Main when a harness on a host
  recovers and nothing else still holds it, and a named session when an
  account recovers.

Any number of rails can listen to the same event. Give each its own `family`;
each then fires independently, with its own threshold and recipient.

**The capacity event and the account event need provider accounts enabled.**
Tightbeam reads each account's usage windows only when provider accounts are
on, and only accounts have usage limits and sign-ins. `harness_recovered`
works without them.

## When they fire

| Event | Fires |
|---|---|
| `capacity_remaining_changed` | A successful usage reading changed a window's remaining percent from the last value known for that window. |
| `harness_recovered` | Once per outage episode on a harness and host, at the first of: a usage limit's hold lifted at its reset, the hourly recovery check passing, a turn succeeding, an unclassified outage's recovery condition met, an unclassified outage's hold expiring, restored credentials, or an operator's repair lifting the hold. |
| `account_recovered` | Once per episode on one account: its usage limit cleared, or a sign-in the provider had rejected working again (renewed, or signed in again). |

`capacity_remaining_changed` compares against the last value known for the
window, from the last successful reading that had it. A failed reading, a
stale one or a reading without that window in between neither fires nor hides a
crossing, as long as the window's last value is still in the account's
retained reading history (7 days). A window absent for longer starts a new
baseline when it returns, so a crossing during that absence is not reported.
An account's first reading of a window is its baseline and does not fire. A rail makes itself fire once per crossing by comparing the before and
after values with its own threshold: "was above 20, now at or below 20" for a
drop, "was below 50, now at or above 50" for a rise. Tightbeam stores the event
only when a rail selects it, so ordinary readings store nothing.

A usage-limit episode can lift its hold at the reset and resolve later, after a
recovery check or a turn succeeds. `harness_recovered` fires at the first and
not again. A new episode begins when the limit is hit again: if a turn
hits the limit after the reset (one window reset while another is still used
up), the outage stays open and its next lift or resolution fires again, even
if that resolution comes before the new reset. This holds whether the hold is
lifted by its reset time or by an account's reset trial. Several sessions
hitting the limit during one hold are one episode. A park with no new limit
hit behind it, such as a process closing, is not a new episode. The existing `harness_health_hold` event and the
`harness-recovery-main-wake` rail are unchanged.

`harness_recovered` reports one outage ending, not that the harness can run
work again. Another outage can still stand on the same harness and host:
another open harness-health outage or an open credential problem.
`event.stillHeld` says which: it is `true` while another outage still holds
the harness there, and `false` when this was the last one. It is read after
the lift, so the last outage to end reports `false`. A park fence on its own,
such as a process closing or a launch settling, is not an outage and does not
count; it clears by itself and queued turns wait for it. A rail
that moves agents back should require `event.stillHeld` to be `false`; the
event still fires for every episode either way. A credential problem and an
outage recorded for the same failure are two holds, reported as two episodes.

`harness_recovered` and `account_recovered` are separate events. When every
account on a harness was out, the harness recovering and its account's limit
clearing are both reported, one as each. Listen to `harness_recovered` for a
harness and host, and to `account_recovered` for one account.

Each event is admitted in the transaction that records its cause, and only
while a loaded rail lists it. A rail that fails to evaluate is logged and does
not stop the reading or the recovery from being recorded.

## Fields

Every event carries:

| Field | Value |
|---|---|
| `event.provider` | The service the harness signs in to: the account's provider, or for a harness without an account, the provider its sessions report. |
| `event.harness`, `event.host` | The harness and host. |
| `event.accountId`, `event.accountLabel`, `event.accountKind` | The account, its label and kind (`subscription` or `api_key`). For `harness_recovered`, the account serving that harness and host, or null. |
| `event.ownerUserId` | The owner: for a harness-health hold, the owner of its held sessions; otherwise the first, by user id, of the users with an active session on the harness. Null when there is none. Provider accounts have no owner of their own. |
| `event.ownerUserIds` | Every user with an active session on the harness, owner first. |
| `event.ownerMainSessionKey` | The owner's Main session, or null. |
| `event.at` | When it happened, in milliseconds. |
| `event.id` | Unique per occurrence; use it to build the notice's `wake_id`. |
| `event.summary` | One plain sentence describing the occurrence, for a notice prompt. |

`capacity_remaining_changed` adds:

| Field | Value |
|---|---|
| `event.window.id`, `event.window.name` | The usage window. |
| `event.window.windowSeconds` | Its length, or null. |
| `event.window.scope`, `event.window.model` | `account` or `model`, and the model a model window counts. |
| `event.window.resetsAt` | When it resets, in milliseconds, or null. |
| `event.before.remainingPercent`, `event.after.remainingPercent` | Remaining percent (100 minus used) at the last known reading and now. |
| `event.before.usedPercent`, `event.after.usedPercent` | Used percent at each. |
| `event.before.resetsAt`, `event.after.resetsAt` | The reset time read at each. |
| `event.before.observedAt`, `event.after.observedAt` | When each was read. |
| `event.direction` | `down` or `up`. |

`harness_recovered` adds:

| Field | Value |
|---|---|
| `event.outage` | What was wrong: a harness-health class (`rate-limit-dead`, `auth-dead`, `adapter_unavailable`, `model_unavailable`, `task_crash`, `interrupted-outcome-unknown`, `other`) or `credential`. |
| `event.reason` | Why it is over: `reset_passed`, `recovery_check_passed`, `turn_succeeded`, `recovery_condition_met`, `hold_expired`, `credential_restored` or `operator_repair`. |
| `event.stillHeld` | `true` while another outage still holds the harness on that host (another open harness-health outage or an open credential problem), read after this lift; `false` when this was the last one. A usage-limit outage whose hold was already lifted at its reset does not count, and neither does a park fence on its own. The summary says so when `true`. |
| `event.openedAt` | When the outage began. |
| `event.episodeId` | The outage episode. |

`account_recovered` adds:

| Field | Value |
|---|---|
| `event.problem` | `usage_limit` or `sign_in`. |
| `event.limitScope` | For a usage limit, the limit's scope. |
| `event.reason` | Why it is over. For a usage limit: `reset_passed`, `assumed_expiry`, `reading_below_limit`, `probe_succeeded`, `turn_succeeded`, `signed_in_again` or `operator`. For a sign-in: `sign_in_renewed` or `signed_in_again`. |
| `event.openedAt` | When the limit was recorded or the sign-in was rejected, when known. |
| `event.resetAt` | For a usage limit, its recorded reset, or null. |
| `event.episodeId` | The episode. |

## Recipients

A rail's notice can go to any session. To name one, set `session_key` to its
key and `owner_user_id` to its owner. To reach the account owner's Main, use
`session_key = { ref = "event.ownerMainSessionKey" }` and
`owner_user_id = { ref = "event.ownerUserId" }`, and require
`event.ownerUserId` to be present in `when`. The examples set
`policy_context = "organization"`, so the rail applies whichever session it
addresses.
