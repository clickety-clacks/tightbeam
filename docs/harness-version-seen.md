# Harness engine version observations

When `TIGHTBEAM_HARNESS_VERSION_SEEN=true`, Tightbeam records an observation
only after a Claude or Codex ACP adapter completes initialization. The value
comes from the engine executable selected for that launch: Claude Code's
selected executable readback, or Codex's resolved executable under the launch
environment. ACP package and protocol versions are not engine versions.

The condition fact contract is:

- `kind`: `harness-version-seen`
- `origin`: `process:tightbeam`
- `scope`: JSON object with exactly `harness`, `engineVersion`, and `firstHost`
- `harness`: canonical string `claude` or `codex`
- `engineVersion`: the adapter-parsed exact engine CLI version
- `firstHost`: the host of the first successfully initialized launch observed
  for that harness and version

The kind is substrate-reserved, so callers cannot forge this producer fact.

The producer uses the durable condition idempotency ledger with key
`harness-version-seen:v1:<harness>:<engineVersion>`. The first successful
transaction wins across hosts, concurrent adapter starts, and gateway restarts;
replays return that original fact and preserve its `firstHost`. A different
engine version has a different key. Adapter-only version changes do not create
another observation.

Discovery consumers should subscribe to the fact kind without assuming a host
in advance, then decode the JSON scope and act on the canonical harness/version
pair. A launch that fails or never completes ACP initialization, or a launch
whose executable/version cannot be attributed, emits no fact. Fact-write errors
are logged and do not affect adapter readiness. The flag is off by default.
