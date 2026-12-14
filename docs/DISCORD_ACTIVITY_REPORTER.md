# Daily observed Discord activity

The release includes an explicit one-shot entry point at
`release/lib/tightbeam-<version>/priv/tools/discord_daily_report.py`. It is not a
sentinel, service, subscription or automatically installed schedule. Python 3.9+
and the system timezone database are required. Run it from the owning Tightbeam
session's durable workdir, with the matching release CLI on PATH:

```sh
python3 "$REPORTER" --journal "$PWD/discord-daily.json" \
  --guild "$GUILD" --observed-start "$FIRST_WATCHER_START" \
  --sender-id "$HARKLIGHT_SENDER"
```

`FIRST_WATCHER_START` is the separately verified original watcher start in
RFC3339 with timezone, not the time the reporter or a restarted watcher starts.
Set it only after the watcher is approved and observed. Keep that value and the
journal across restarts. Add `--account <name>` to use an existing named
Harklight connection. The reporter does not read Discord credentials or call
Discord. It uses the existing CLI session's identity and native Harklight route.
Use one serial session owner and one journal for this scope/destination.

The metric is new messages observed by Tightbeam, across every visible channel
in the explicitly selected guild. It includes bot messages; mentions count once
as messages. It is not a historical Discord total or a guarantee of watcher
uptime. Each report contains only its date/window, message total and per-channel
IDs and counts. Message text, authors and author names never reach the reporter.

At or after 08:00 America/Los_Angeles, the reporter processes uncompleted local
calendar days through yesterday. Each window is midnight inclusive to the next
midnight exclusive, converted to gateway filing-time milliseconds. Spring and
fall transition days span 23 and 25 hours. The first window starts at the later
of midnight or the original observed watcher start and is labeled partial when
appropriate. Before 08:00 PT, the reporter sends nothing. Genuine zero totals
are journaled without an FYI; read failures leave a pending window and return a
nonzero exit. Missed nonzero days produce one new FYI per recovered day, oldest
first. Repeated runs skip committed and zero windows.

## Existing wakes across daylight saving time

On a gateway whose local cron timezone is verified as UTC, an existing periodic
wake with `--cron '0 15,16 * * *'` covers both 08:00 PT offsets without changing
the scheduler. In summer 15:00 UTC is 08:00 PT; 16:00 is a journaled no-op. In
winter 15:00 UTC is 07:00 PT and does nothing; 16:00 is 08:00 PT. Cron delivery
starts the ordinary session turn, so delivery/turn delays can make a report
late; this is not a realtime execution guarantee. Re-read the gateway timezone
before choosing the cron expression. Do not change the gateway timezone merely
to deploy this reporter. Use the existing wake owner's ordinary execution route
to invoke the one-shot command, not an every-message subscription.

Schedule creation requires separate approval after the released bytes and
watcher are verified. The prompt must name the exact released reporter path,
CLI, journal, scope, original observed start and approved sender/connection.
Preserve the returned root wake ID. Roll back the schedule with
`tightbeam cancel-wake <root-wake-id>` and read its cancellation result; already
delivered turns may need to finish or be stopped separately. Keep the journal.
This rollback changes neither watcher state nor credentials and cannot retract
an FYI already committed. No gateway restart or new scheduling infrastructure
is needed. Source installation alone performs none of these actions.

## Restart and uncertain delivery

The workdir journal is atomically replaced and synced. It contains only
configuration, fixed windows, aggregate counts, send state and returned native
operation/message/handle identifiers. It is written as `sending` before the
native command executes. A committed result completes the window. A definite
new-send refusal preserves the prepared report for a later attempt.

Known uncertain sends are reconciled by native `tightbeam harklight-settle`
using the saved operation ID. An uncertain/failed settlement never authorizes
a new send. The native response explicitly reporting that the original send
is already settled as committed also completes the window. If no operation ID survived, the reporter stops without sending
that report again. Inspect the original session/native operation records first;
then attach the independently recovered ID:

```sh
python3 "$REPORTER" <same configuration arguments> \
  --reconcile YYYY-MM-DD --operation-id <original-operation-id>
```

If authoritative reconciliation instead proves that no send occurred, explicitly
allow the prepared window to retry with `--confirm-unsent YYYY-MM-DD` and the
same configuration. That assertion is an operator decision, not an inference
from a missing local ID. Ordinary native sends allocate their own operation ID;
the reporter does not claim exactly-once visible delivery through the crash
window between external commit and saving its CLI response. Never reset or
delete the journal to bypass an uncertain result.
