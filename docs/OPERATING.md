# Operating Tightbeam

## Check readiness

Read the gateway log's boot summary. `READY: … can run turns.` names the
harnesses that can run turns. `NOT READY` lists the gaps and how to resolve
them. The service can be running and accepting connections while no harness
can run a turn. After the boot summary reports readiness, send a message
to an agent and check that it replies.

## Remove an installation

Stop and disable the gateway and Chat before removing their files. Use the
scope for each service in the table, then remove the corresponding service
definitions. On Linux, reload systemd in the scopes you changed.

| Platform | Gateway | Chat |
| --- | --- | --- |
| Linux | `tightbeam.service` under `~/.config/systemd/user` in quick mode or `/etc/systemd/system` in full mode | `tightbeam-chat.service` under `~/.config/systemd/user` |
| macOS | `com.tightbeam.gateway.plist` under `~/Library/LaunchAgents` in quick mode or `/Library/LaunchDaemons` in full mode | `com.tightbeam.chat.plist` under `~/Library/LaunchAgents` |

Remove the setup-created `~/.local/bin/tightbeam` symlink. The gateway
release files are under `~/.local/share/tightbeam` in quick mode and
`/opt/tightbeam` in full mode. Chat's program files are under
`~/.local/share/tightbeam-chat`. On Linux, Chat also has settings in
`~/.config/tightbeam-chat/server.env` and an hourly release check,
`tightbeam-chat-release-watch.timer` and its `.service`, under
`~/.config/systemd/user`; disable the timer before removing them. A quick
install from Homebrew also has a watcher that upgrades Tightbeam after each
`brew upgrade`: `com.tightbeam.upgrade.plist` under `~/Library/LaunchAgents` on
macOS, or `tightbeam-upgrade.path` and its `.service` under
`~/.config/systemd/user` on Linux. Disable it before removing its files. Remove the
release files belonging to the installation you're removing.

If you installed with Homebrew, uninstall the formula to remove its copy.
For an npx install, remove its downloaded release files under
`~/.local/share/tightbeam-install`. Check that neither service is still
running or listening on its configured port.

Keep your base directory if you want to retain your installation's identity,
credentials, sessions, and work records. It defaults to `~/.tightbeam`.
Check your configured base directory before removing any program files so
you can preserve your data.

[Upgrades](UPGRADE.md#installations-made-by-tightbeam-setup) keep the running
release and the one before it, and remove older ones from
`~/.local/share/tightbeam/builds` and `~/.local/share/tightbeam-install`. They
leave `/opt/tightbeam/builds` alone. In the base directory, `upgrade-backups`
holds the database as it was before the last upgrade, and `upgrade.log` holds
the output of background upgrades.

## Edit an included guidance file

To replace a whole organization guidance file that archetypes include, use
`--guidance <name>`. The name omits the `.md` suffix: `--guidance org-policy`
publishes `guidance/org-policy.md`, which archetypes read with
`#include "org-policy.md"`. It does not require an archetype of that name.
Save the previous text before editing:

```sh
cp <base_dir>/identity/guidance/org-policy.md policy-before.md
tightbeam identity edit --guidance org-policy --file policy.md
tightbeam identity status <archetype>
# To reverse:
tightbeam identity edit --guidance org-policy --file policy-before.md
```

Without `--file`, the command reads the whole file from stdin. `--key`
supplies an idempotency key. This uses the same candidate validation,
publication and served-identity update as the shared manual command below.

## Edit the shared operating manual

Every archetype's guidance includes `guidance/operating-manual.md`, whether
the archetype is the org's own (`default`) or comes from a learned kungfu
bundle (`<bundle>.<name>`). An org can replace that shared manual with its
own text. First run `tightbeam identity status` and compare its
`liveRevision` and `sourceRevision`. If they differ, main holds changes that
were never published: the working-tree file below is not what archetypes are
served, and this edit would publish those changes too. Take the served text
from the live revision instead
(`git -C <base_dir>/identity show tightbeam/live:guidance/operating-manual.md`),
or settle main first. When they match, an admin publishes the manual with:

```sh
cp <base_dir>/identity/guidance/operating-manual.md manual-before.md
cp manual-before.md manual.md   # edit manual.md
tightbeam identity edit --operating-manual --file manual.md
```

If `<base_dir>/identity/guidance/operating-manual.md` does not exist, the
org has no copy of its own yet and every archetype is served the manual
shipped with Tightbeam. Start from that text instead: it is
`priv/guidance/operating-manual.md` in the Tightbeam release you run, and in
the Tightbeam source at that release's tag. Keep it as `manual-before.md`.

The file is the whole manual, not an addition to it. The edit goes through
the same validation and publication as any `identity edit`: it is refused,
and nothing changes live, if the manual does not render for every archetype
or if the live identity moved while it was being made. A successful edit
returns the new `liveRevision`.

Check what each archetype is now served with
`tightbeam identity status <archetype>`; its `guidance` field holds the
rendered guidance per harness. Publishing does not reach running sessions;
`tightbeam identity apply --all` asks them to re-read.

To reverse the edit, publish the earlier text through the same command:

```sh
tightbeam identity edit --operating-manual --file manual-before.md
```

## Further reference

- [Smoke runbook](SMOKE.md) for checking core user journeys.
- [Firehose](firehose.md) for live change delivery, recovery limits, and snapshot costs.

## Tombstoning stored artifact content

Use `tightbeam artifact-content-tombstone <sha256> --reason "no longer needed"`
for a known content blob. It replaces that blob atomically with a tombstone,
leaving artifact records and source files unchanged. Every artifact sharing the
SHA-256 sees the same tombstone. Repeated calls preserve the original audit.
Unknown hashes are refused.

The file starts with `TIGHTBEAM-ARTIFACT-BLOB-TOMBSTONE-V1` and a newline, then a
JSON object containing `who` (authenticated principal), `when` (Unix milliseconds),
`why`, `sha256` and `size` (the original byte count). Content fetch and verification
report `tombstoned: <reason>` with the actor and time instead of returning marker
bytes or reporting a hash mismatch. Store usage includes the small tombstone file
in place of the original blob, including after a restart.

A new capture of identical content restores the real blob at its existing hash.
This lets an explicit capture take custody of those bytes again; it does not
quarantine the tombstone as corruption. Existing artifact records become readable
again. Tombstoning and upload publication run through the same store owner, so
an upload already in flight may restore the content when it finishes.

Any authenticated session or organization credential may tombstone a known blob;
device credentials cannot use this command. No additional ownership or admin
policy applies. The audit records the session principal or selected organization
identity (including its role when `--as` is used).

The store validates the content hash before recognizing a marker. Ordinary
captured bytes that begin with the magic line remain content when their digest
matches the blob address; only a mismatch plus exact tombstone metadata for that
address is treated as a tombstone. If a write response is lost, the CLI reports
an uncertain mutation and advises against retrying automatically: a capture may
have restored content since the first call.

## Free space kept for the disk

Tightbeam stops storing artifact contents when the disk holding them runs low.
By default it keeps 10 GiB or 10% of the disk free, whichever is smaller. To keep
a different amount free, set `TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES`,
`TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_PERCENT` or both when starting the gateway.
Setting either one replaces the default; with both set, the larger applies.

## Blobs on a secondary drive

`TIGHTBEAM_ARTIFACT_BLOB_SECONDARY_ROOTS` is a colon-separated list of secondary
directories. Its default is empty, which continues to refuse blob symlinks.
Configure the directories when starting the gateway. A blob path may then link
to a regular file whose realpath is inside one of those directories; targets
outside them, including nested links that escape, are refused. Dangling links
are reported as `artifact_blob_symlink_dangling`. Fetch and evidence verification
read and hash the relocated bytes. Archive-home symlink rules are unchanged.

Relocated blobs still count their full target size toward the store's logical
budget; moving a blob frees space on the primary volume without increasing that
budget. Startup counts each blob reference by its target size. A dangling link
counts only the link's own size and does not prevent startup.

Tombstoning atomically replaces the primary symlink with a regular tombstone
file, then removes the secondary target only after rechecking that it is a
regular file inside a configured root and its hash matches. It never writes
through the link. If secondary cleanup fails, the marker remains and the error
reports the secondary path and cause; repeated tombstone calls preserve that
marker without retrying cleanup. After replacement, only the marker counts
toward the store's budget. This setting provides read
support and does not move files automatically or impose a size threshold.

Re-capturing identical relocated content deduplicates against the verified target:
the symlink and secondary file remain unchanged, even if that file is read-only.
If relocated bytes no longer match, the existing repair path can replace the
primary link with the good staged bytes. It does not overwrite the secondary
file.
