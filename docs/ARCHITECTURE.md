# Architecture (Elixir gateway)

The tenets in the spec decide all arguments; this file only maps the code.

The [Gateway crash paths](gateway-crash-paths.md) inventory links each recovery boundary to its tests and remaining coverage gaps.

## Supervision tree

Children appear in startup order for an isolated single-host gateway. A
deployment can have one credential worker per configured host, and enabled
features can add runtime children.

<!-- supervision:start -->
- `Tightbeam.Supervisor` — `:rest_for_one`, 3 restarts / 30 seconds
  - `Tightbeam.Diagnostics`
  - `Tightbeam.DB`
  - `Tightbeam.Boot`
  - `Tightbeam.LaneRegistry`
  - `Tightbeam.TurnTaskSupervisor`
  - `Tightbeam.LaneSupervisor`
  - `Tightbeam.RuntimeSupervisor` — `:one_for_one`, 50 restarts / 30 seconds
    - `Tightbeam.Credentials (per configured host)`
    - `Tightbeam.ModelCatalog`
    - `Tightbeam.Retention`
    - `Tightbeam.WorkspaceCleanup`
    - `Tightbeam.ArtifactBlobStore`
    - `Task`
    - `Tightbeam.Firehose.Hub`
    - `Tightbeam.RailEpisodes`
    - `Tightbeam.TurnObservations`
    - `Tightbeam.ListenerLifecycle`
    - `Tightbeam.WakeScheduler`
    - `Tightbeam.FileHandleWatch`
    - `Tightbeam.HarklightReceipts`
    - `Tightbeam.HarklightBounces`
    - `Tightbeam.HarklightWakes`
    - `Tightbeam.HarklightSendRecovery`
    - `Tightbeam.HarklightFocus`
    - `Tightbeam.CoordinatorHoldDecisions`
    - `Tightbeam.Spinup.Flight`
    - `Tightbeam.AdapterSupervisor`
    - `Tightbeam.RunningModel`
    - `Tightbeam.AdapterCoordinator`
    - `Tightbeam.Productions.BubbleSweeper`
    - `Tightbeam.PathNotes`
    - `Tightbeam.LaneManager`
    - `Tightbeam.HolderProd.Scheduler`
    - `Tightbeam.HarnessHealth.RecoveryScheduler`
    - `Tightbeam.SentinelSupervisor`
    - `Bandit (HTTP and WebSocket listener)`
    - `Tightbeam.DecisionRelay`
<!-- supervision:end -->

## Modules

    db.ex            single writer, pinned PRAGMAs, transaction/1, typed errors
    ledger.ex        THE turns ledger — ordering/one-per-session/CAS terminals/
                     wake dedupe/conservation, all enforced in SQL  ← EXEMPLAR
    event_log.ex     verb events, lifecycle events, boot epochs (dirty-exit
                     inference at next boot; clean stamp in prep_stop)
    projection.ex    messages projection (one-way cache); dedupe tri-state
    org.ex           session registry: wire identity + provenance + pointer
                     chains (owner-only for wire callers)
    session_lane.ex  per-session turn runner; Ledger is the queue; monitors,
                     never links; quarantine on failed_unknown
    lane_manager.ex  the Reconciler: boot+periodic scan IS the liveness
                     guarantee; doorbells are optimization
    acp/conn.ex      adapter Port owner; ndjson; async request protocol;
                     orphan quiescence signal
    acp/adapter.ex   harness session layer; fable-trap model rule
    application.ex   the tree; boot.ex the one-shot; id.ex shared ids

## The turn pipeline (the one flow to understand)

    post/wake → ONE transaction: Projection message + Ledger turn (seq =
    execution order) → LaneManager.ensure_lane/nudge → SessionLane claims
    (one-per-session in SQL) → TurnTask → Acp.Adapter.prompt → persist reply →
    Ledger CAS terminal → publishedAt.
    Crash anywhere: Reconciler recovers; running turns become failed_unknown,
    never auto-retried. Every accepted prompt reaches exactly one terminal
    state (the conservation law).


### Remote workspace setup failures

A nonzero exit from remote workspace setup raises
`Placement.RemoteWorkspaceSetupError` with the configured host name and exit
status. The failed turn's transcript explains that Tightbeam could not prepare
the remote workspace and that the prompt was not sent. Command output, workspace
paths and session marker contents are not included in this explanation.
Harness-health observation and recovery continue to classify the failure as
`task_crash`, with the existing redelivery and retry policy.
