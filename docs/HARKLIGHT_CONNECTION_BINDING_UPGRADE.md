# Harklight connection binding upgrade

A successful Server send could remain pending locally when another connection
returned the same sender and item ID. Settlement now binds the original saved
operation on its saved account. It replays the original operation and prepared
bytes; it does not prepare a replacement send.

The persisted `payload.account` is the connection discriminator. Missing and
JSON-null accounts mean the implicit gateway connection; a literal named account
`default` remains distinct. Two partial unique indexes retain sender/item
uniqueness within each connection, including the implicit default. Request and
lifecycle keys include the existing gateway conversation handle. Origins,
operation IDs, handles, authorization and prepared payloads remain unchanged.
A known handle stays on its saved connection: an explicit conflicting account is
refused before an Agent send. Matching and omitted accounts continue on the saved
connection; the refusal names it and explains how to continue.

The binding migration copies existing requests and lifecycle rows, replaces the
keys and indexes, and commits its marker in one database-owner migration
transaction. A failed transaction leaves the old data, keys and marker state.
The optional legacy item mapping has its own atomic, marker-selected transition
when that component is enabled. No live database export or repair is required.

Rollback floor: the first release containing this change. Earlier binaries may
start with the migrated storage but use global item reads and incompatible
conflict targets. They are unsafe on it, even before a duplicate arrives. Do not
roll back a migrated database to an older binary. Restoring a pre-upgrade backup
also discards later local operations and captured replies; reconcile those
external effects before any such restore. Prefer a forward fix.

Item-only commands preserve unique matches. With duplicate matches, existing
handle and operation selectors retain their routes; `--account` can choose a
connection. An ambiguous bare command reports matching connections and the exact
selector spelling, including the implicit default. No connection is chosen by
insertion order.
