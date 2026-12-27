# GitHub observer setup

The optional `uncle-enzo/github-watch` sentinel uses Python 3 and the GitHub CLI with a read-capable login. Configure its `GH_CONFIG_DIR` for the chosen host. Learning Enzo registers the declarations. Enabling the sentinel is a separate host action.

The deliverator and generic elect the GitHub skills. The e2e-modifier elects the change and observation skills. An organization can narrow the list to its local practice. Keep elective rule templates in skills until the organization chooses to publish a copy with its own selectors. The sentinel reads GitHub only for demanded subjects or repository-label pairs. With the sentinel disabled, roles can reconcile GitHub state directly.

For issue intake, agree with the repository owner on the selection label, the executive that receives requests, the owning user for keyed work, and whether the delivery owner may post and edit an issue comment. The executive registers the standing subscription described in `intake.md`. The watcher uses read access. Any authorized comment writes use the delivery owner's repository access.

## Optional running-build observer

The optional `uncle-enzo/build-watch` sentinel uses Python 3 on macOS or Linux.
Learning Enzo registers it; enabling it is a separate host action. Configure
`BUILD_WATCH_TARGETS` as a JSON object mapping deployment route names to full
running-version endpoint URLs, for example:

```json
{"web-a":"https://chat.example.org/__chat/version"}
```

This is a configured example, not an assertion that a deployed route is reachable.
Chat's `server/chat-server.mjs` serves `GET /__chat/version` with
`product: "tightbeam-chat"`, `tag` and `sourceCommit`. Confirm the selected
route reaches that service. Other products can expose the same JSON fields at
their configured endpoint. The watcher reads only demanded configured routes,
once per minute while running; `--once` performs one demand pass. It advertises
coverage with `fact-producer-claim` and posts through `sentinel post`.
An exact product/tag/sourceCommit match posts `build.observed`; a different
build or failed read posts nothing. Publication remains the responsibility of
`uncle-enzo/github-watch/release.published`. This observer performs no install,
restart, promotion or rollback.

Scope is the compact JSON array
`["tightbeam-chat","web-a","v0.1.160","956c0fdf944b1a73388f70e148a1cb86e8d85da1","<progress ID>"]`.
Use the owner’s progress attest ID requesting this observation as the final
value. Reuse that ID for retries; create a fresh progress record for a later
check of the same build after rollback. Encode with no whitespace between
elements (`json.dumps(values, ensure_ascii=False, separators=(",", ":"))`).
The post key is `enzo-build:` plus SHA-256 of the UTF-8 compact JSON array
`["uncle-enzo/build-watch/build.observed",scope]`, where scope is a string.
Retries keep the same key and the same scope, tag and revision details;
the gateway records source and observation time.

Register an assignment-linked condition wake before reading current state.
That wake supplies demand; do not add a duplicate sentinel subscription.
Without this optional watcher, the owner can read the configured service directly.
See the release skill for follow-up, fallback and measurement instructions.
