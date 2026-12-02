# Cold-history archive

Tightbeam can keep the bulky payloads of long-retired sessions outside
`state.db` while their history stays readable through the normal reads. The
feature ships in stages. This release contains the **reader stage only**:
nothing is archived, moved or deleted, and with no archive present every
read behaves exactly as before.

## What the reader stage adds

- **Schema.** Empty catalog and membership tables (`cold_history_root`,
  `cold_history_segments`, `cold_history_members`, `cold_history_batches`,
  `cold_history_grant`) and three guard triggers, stamped as
  `cold-history-reader-v1` and re-validated at every boot.
- **Membership-aware reads.** Transcript pages, message replay and detail,
  turn detail, and tool-call and turn-event pages and detail read a
  payload from the archive only when that row's membership says it is
  archived. Text that merely looks like an archive placeholder is plain
  content.
- **Guards.** While a session has archived payloads it cannot be
  reactivated, given a new turn, or given a runtime or harness change until
  its payloads are restored.
- **Compatibility.** The turn-event startup shape check also accepts the
  archiver stage's scoped update guard, so rolling back from a future
  archiver release to this release still starts.

## Archive root

`TIGHTBEAM_COLD_HISTORY_ROOT` sets the root; the default is `cold-history`
in the base directory. The root may be another filesystem, for example an
external drive. It holds a marker file, `tightbeam-cold-history.json`,
whose id is recorded in the database together with the root's path, and
segments under `v1/`.

A read is served only when:
- the configured root equals the recorded path, and
- that root's marker equals the recorded id.

| Situation | Response |
| --- | --- |
| Drive unplugged, or an empty mount point | `archive_root_unavailable`. Reads recover by themselves within about a second of the drive returning |
| A different disk at the same path | `archive_root_mismatch` |
| The setting changed to another path | `archive_root_not_bound_here` until `Tightbeam.ColdHistory.rebind_root/1` verifies every required segment there |
| A slow drive | Reads time out after 2 s (`read_timeout`), then fail fast for 5 s (`archive_root_degraded`) before retrying |
| Missing segment or item | `segment_missing` or `item_missing` |

Every case returns `history_archive_unavailable` (HTTP 503) with the reason
in the message. Archived history is never returned as empty or as
placeholder text. Authorization runs first: a caller who may not see the
session gets the same answer as for a session that does not exist, and the
archive is not touched.

## Backups and restores

The reader stage has no archives to back up. Once archives exist:

1. Take the database snapshot first.
2. Copy the segments that snapshot references from the configured root,
   with the root's marker.
3. Verify each copy's SHA-256 against the snapshot's catalog, and only then
   mark the set complete.

To restore elsewhere, point `TIGHTBEAM_COLD_HISTORY_ROOT` at the restored
root and run `rebind_root`.

## Rollback

From this release to an earlier one: with no archive present (always the
case for the reader stage), the earlier release starts on this database;
the extra empty tables and triggers are ignored. Once a later archiver stage
has archived anything, every segment must be restored before rolling back
below this release.
