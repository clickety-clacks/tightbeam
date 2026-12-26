//! Hand-parsed CLI arguments.
//!
//! Multiple explicit identity flags are rejected. Inside a session workdir,
//! omission lets the gateway derive the principal from the discovered session
//! credential.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::command_contract::{CommandSpec, ParamSpec, ParamType, Surface};
use crate::harnesses::{HarnessCatalog, Onboarding};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Identity {
    Role(String),
    User(String),
    Process(String),
    Session,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    Session(String),
    Role(String),
    User(String),
}

/// One tune invocation changes one control dimension. Encoding the legal forms
/// here keeps partial multi-control requests out of the gateway entirely.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TuneControl {
    Harness {
        harness: String,
        model: Option<String>,
        effort: Option<String>,
        context: Option<String>,
    },
    Model {
        model: String,
        effort: Option<String>,
        context: Option<String>,
    },
    Effort(String),
    Fast(String),
    Host(String),
    Account(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AccountAction {
    List,
    Show(String),
    Use(String),
    Rename { account: String, label: String },
    Enable(String),
    Disable(String),
    Remove(String),
    Verify(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CapacityAction {
    Show {
        account: Option<String>,
        refresh: bool,
    },
    History {
        account: String,
    },
    Forecast {
        account: Option<String>,
    },
    Health,
    Watch {
        account: Option<String>,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub enum Command {
    Accounts {
        identity: Identity,
        action: AccountAction,
        json: bool,
    },
    Capacity {
        identity: Identity,
        action: CapacityAction,
        json: bool,
    },
    Help,
    /// Help for one named command: `tightbeam assimilate --help`, `tightbeam help
    /// assimilate`. Printing the whole manual in answer to a question about one
    /// command buries the answer it was asked for.
    CommandHelp(String),
    /// Print only the nearest session marker's non-secret session key.
    IdentityCurrent,
    GatewayVersion,
    Doctor {
        identity: Identity,
        json: bool,
        base_dir: Option<String>,
    },
    Wake {
        identity: Identity,
        target: Target,
        prompt: String,
        after_ms: Option<String>,
        at: Option<String>,
        cron: Option<String>,
        condition_kind: Option<String>,
        condition_scope: Option<String>,
        predicate: Option<serde_json::Value>,
        assignment_id: Option<String>,
        after_turn: bool,
        wait_reason: Option<String>,
        replace_queued: bool,
        prod_id: Option<String>,
        idempotency_key: Option<String>,
        /// Sender-elected delivery class. The vocabulary is extensible, so the
        /// CLI validates only that a supplied name is non-empty.
        class: Option<String>,
    },
    Condition {
        identity: Identity,
        kind: String,
        scope: Option<String>,
        idempotency_key: Option<String>,
        payload: Option<String>,
    },
    FactGet {
        identity: Identity,
        kind: String,
        scope: Option<String>,
    },
    FactDemand {
        identity: Identity,
        prefixes: Vec<String>,
    },
    FactProducerClaim {
        identity: Identity,
        producer: String,
        kinds: Vec<String>,
        live_for_ms: String,
    },
    FactProducers {
        identity: Identity,
    },
    HarnessHealthObserveOther {
        identity: Identity,
        harness: String,
        host: String,
        source_session: String,
        description: String,
        evidence_mode: String,
        observed_state: String,
        exact_error: Option<String>,
        exact_probe: String,
        output_digest: Option<String>,
        recovery_condition: String,
        not_known_class: String,
        observed_at: Option<String>,
        valid_until: String,
        world_status: String,
        redaction_confirmed: bool,
        idempotency_key: String,
        correlation_id: Option<String>,
    },
    HarnessHealthResolveOther {
        identity: Identity,
        harness: String,
        host: String,
        incident_id: Option<String>,
        observed_state: String,
        exact_probe: String,
        output_digest: String,
        recovery_condition_digest: String,
        cause: String,
        observed_at: Option<String>,
        accepted_at: Option<String>,
        idempotency_key: String,
        session_key: Option<String>,
        correlation_id: Option<String>,
    },
    HarnessHealthReviewOther {
        identity: Identity,
        incident_id: String,
        outcome: String,
        named_class: Option<String>,
        cause: String,
        idempotency_key: String,
    },
    HarnessHealthClosePromotion {
        identity: Identity,
        promotion_id: String,
        named_class: String,
        spec_artifact_id: String,
        spec_ref: Option<String>,
        spec_sha256: Option<String>,
        review_artifact_id: String,
        review_attest_id: String,
        review_assignment_id: String,
        candidate_commit: String,
        idempotency_key: String,
    },
    HarnessHealthEvidenceOther {
        identity: Identity,
        incident_id: String,
    },
    HarnessHealthRetry {
        identity: Identity,
        incident_id: String,
    },
    ArtifactRecord {
        identity: Identity,
        kind: String,
        title: String,
        origin_path: String,
        description: Option<String>,
        work_item_id: Option<String>,
        content_sha256: Option<String>,
        content_base64: Option<String>,
        produced_by_assignment_id: Option<String>,
        allow_unpinned: bool,
    },
    ArtifactContentTombstone {
        identity: Identity,
        sha256: String,
        reason: String,
    },
    ArtifactContentFetch {
        identity: Identity,
        artifact_id: String,
    },
    ArtifactContentPromote {
        identity: Identity,
        artifact_id: String,
    },
    ArtifactContentCapacity {
        identity: Identity,
    },
    WorkspaceCleanup {
        identity: Identity,
        action: String,
        session_key: Option<String>,
        reason: Option<String>,
    },
    Artifacts {
        identity: Identity,
        work_item_id: Option<String>,
        session_key: Option<String>,
    },
    PeopleMessage {
        verb: String,
        params: serde_json::Value,
    },
    HarklightCapture {
        session: String,
        envelope: serde_json::Value,
    },
    HarklightSend {
        identity: Identity,
        session: String,
        sender_id: String,
        display_name: Option<String>,
        title: String,
        message_type: String,
        message_kind: Option<String>,
        importance: Option<String>,
        ask: Option<String>,
        stake: Option<String>,
        by_when: Option<String>,
        thread: Option<String>,
        reply: bool,
        body: Option<String>,
        choices: Vec<String>,
        choice_groups: Option<serde_json::Value>,
        files: Vec<String>,
        answer_ui: Option<String>,
        vendor_session_id: Option<String>,
        supersedes: Vec<String>,
        decision_request_id: Option<String>,
        filing_wake_id: Option<String>,
        progress: Option<u32>,
        progress_stage: Option<String>,
        progress_note: Option<String>,
        progress_plan_json: Option<String>,
        blocked: Option<String>,
        next_update_due: Option<String>,
        account: Option<String>,
        mementos: Option<Vec<String>>,
    },
    HarklightProgress {
        identity: Identity,
        message: String,
        percent: Option<u32>,
        stage: Option<String>,
        note: Option<String>,
        progress_plan_json: Option<String>,
        blocked: Option<String>,
        next_update_due: Option<String>,
        account: Option<String>,
        mementos: Option<Vec<String>>,
        clear_mementos: bool,
    },
    HarklightBriefingsCatchup {
        identity: Identity,
        limit: Option<u32>,
        rule: Option<String>,
    },
    HarklightRevise {
        identity: Identity,
        message: String,
        base_revision: i64,
        title: Option<String>,
        body: Option<String>,
        choices: Vec<String>,
        clear_choices: bool,
        session: Option<String>,
        in_reply_to: Option<String>,
        account: Option<String>,
        mementos: Option<Vec<String>>,
        clear_mementos: bool,
    },
    HarklightRetract {
        identity: Identity,
        message: String,
        session: Option<String>,
        in_reply_to: Option<String>,
        account: Option<String>,
    },
    HarklightSettle {
        identity: Identity,
        message: Option<String>,
        op_id: Option<String>,
        account: Option<String>,
    },
    HarklightListenerRestore {
        identity: Identity,
        handle: String,
    },
    HarklightRead {
        identity: Identity,
        handle: String,
    },
    HarklightAck {
        identity: Identity,
        handle: String,
        event: String,
    },
    HarklightReply {
        identity: Identity,
        handle: String,
        request: String,
        in_reply_to: String,
        body: String,
        op_id: Option<String>,
    },
    HarklightResult {
        identity: Identity,
        handle: String,
        request: String,
        in_reply_to: String,
        status: String,
        op_id: Option<String>,
    },
    HarklightFollow {
        identity: Identity,
        message: Option<String>,
        handle: Option<String>,
        account: Option<String>,
    },
    HarklightRetry {
        identity: Identity,
        all: bool,
        message: Option<String>,
        handle: Option<String>,
        account: Option<String>,
    },
    /// A command parsed from its wire description (`priv/wire_commands.json`)
    /// because no hand-written parser handles it. Parameters are in wire names.
    Described {
        identity: Identity,
        verb: String,
        params: Vec<(String, serde_json::Value)>,
    },
    /// Substrate-reserved: the PreToolUse hook reporting that this session is
    /// about to run `artifact-record`. Carries no identity flag because the
    /// observation is the session's by definition — the gateway resolves the
    /// turn from the session token, so there is nothing for a flag to say.
    ToolCallObserved,
    /// Substrate statute check for the GitHub PreToolUse hook. It reads raw
    /// tool-call JSON from stdin and uses the supplied TOML refusal template.
    GithubAuthCheck {
        text_template: Option<String>,
    },
    Spawn {
        identity: Identity,
        owner_user_id: Option<String>,
        display_name: String,
        idempotency_key: String,
        archetype: Option<String>,
        harness: Option<String>,
        /// A model field the operator NAMED. `None` is a flag they did not
        /// pass; `Some(None)` is one they passed empty — "the vendor's default
        /// window", "no tier" — which is a real selection and a different
        /// request from silence. Collapsing the two is how an explicit choice
        /// arrives downstream as an omission and gets inherited over.
        model: Option<Option<String>>,
        effort: Option<Option<String>>,
        context: Option<Option<String>>,
        handle: Option<String>,
        host: Option<String>,
        work_item_id: Option<String>,
        /// A provider account to pin the session to; it supplies the harness
        /// and host when those are not named.
        account: Option<String>,
    },
    List {
        identity: Identity,
    },
    RoleBind {
        identity: Identity,
        role: String,
        session_key: String,
    },
    Retire {
        identity: Identity,
        session_key: String,
        idempotency_key: Option<String>,
        keep_open_descendants: bool,
        acknowledge_loss: bool,
        dry_run: bool,
    },
    RetireWithdraw {
        identity: Identity,
        session_key: String,
        reason: String,
    },
    SessionReparent {
        identity: Identity,
        session_key: String,
        parent_session_key: String,
        assignment_id: Option<String>,
        idempotency_key: String,
    },
    SessionCustodyTransfer {
        identity: Identity,
        from_session_key: String,
        to_session_key: String,
        parent_session_key: Option<String>,
        idempotency_key: String,
    },
    SessionPoSet {
        identity: Identity,
        session_key: String,
        po_role: String,
        idempotency_key: String,
    },
    SessionRename {
        identity: Identity,
        session_key: String,
        display_name: String,
    },
    DecisionWatch {
        owner: String,
    },
    SessionConnect {
        identity: Identity,
        session_key: String,
    },
    Tune {
        identity: Identity,
        session_key: String,
        control: TuneControl,
    },
    Assign {
        identity: Identity,
        mementos: Vec<(String, String)>,
        subject: String,
        target: Target,
        idempotency_key: Option<String>,
        work_item_id: Option<String>,
        owner_user_id: Option<String>,
        reviews: Option<String>,
        effect_kind: Option<String>,
        files: Option<Vec<String>>,
        succeeds: Option<String>,
        parent_assignment: Option<String>,
    },
    Dispatch {
        identity: Identity,
        mementos: Vec<(String, String)>,
        subject: String,
        holder: String,
        work_item_id: Option<String>,
        owner_user_id: Option<String>,
        effect_kind: Option<String>,
        workdir_root: Option<String>,
        brief: String,
        idempotency_key: Option<String>,
        succeeds: Option<String>,
        parent_assignment: Option<String>,
    },
    Ask {
        identity: Identity,
        target: Target,
        question: String,
        assignment_id: Option<String>,
    },
    Answer {
        identity: Identity,
        request_id: String,
        answer: String,
    },
    Return {
        identity: Identity,
        request_id: String,
        reason: String,
    },
    OperatorAsk {
        identity: Identity,
        question: String,
        note: Option<String>,
        options: Option<Vec<String>>,
        project: Option<String>,
        assignment_id: Option<String>,
        work_item_id: Option<String>,
        deadline_ms: Option<String>,
        supersedes: Option<String>,
    },
    SavedRuleSet {
        identity: Identity,
        role: String,
        file: String,
    },
    SavedRuleWithdraw {
        identity: Identity,
        role: String,
        name: String,
    },
    SavedRuleShow {
        identity: Identity,
        role: Option<String>,
        session: Option<String>,
    },
    OperatorRule {
        identity: Identity,
        request_id: String,
        decision: Option<String>,
        response: Option<String>,
        rationale: Option<String>,
        harklight_message: Option<String>,
        harklight_revision: Option<String>,
        harklight_answered_at: Option<String>,
    },
    OperatorWithdraw {
        identity: Identity,
        request_id: String,
        reason: String,
    },
    DecisionRequests {
        identity: Identity,
        status: Option<String>,
    },
    DecisionRequestsCatchup {
        identity: Identity,
        limit: Option<u32>,
        cursor: Option<String>,
    },
    DecisionRequest {
        identity: Identity,
        request_id: String,
    },
    AssignmentStopTurn {
        identity: Identity,
        assignment_id: String,
        reason: String,
    },
    CancelTurn {
        identity: Identity,
        session_key: String,
    },
    RevokeAssignment {
        identity: Identity,
        assignment_id: String,
        reason: String,
    },
    AssignmentOpenerAccept {
        identity: Identity,
        assignment_id: String,
        to_session_key: Option<String>,
    },
    ReopenAssignment {
        identity: Identity,
        assignment_id: String,
        reason: String,
    },
    RepairAssignment {
        identity: Identity,
        assignment_id: String,
        action: String,
        model: Option<String>,
        effort: Option<String>,
        context: Option<String>,
        outcome: Option<String>,
        turn_seq: Option<String>,
        idempotency_key: String,
    },
    AssignmentCommitRefCorrect {
        identity: Identity,
        assignment_id: String,
        commit_refs: Vec<serde_json::Value>,
        reason: String,
        evidence_artifact_id: String,
        idempotency_key: String,
    },
    WorkItemCreate {
        identity: Identity,
        owner_user_id: Option<String>,
        mementos: Vec<(String, String)>,
        title: String,
        spec_ref_name: Option<String>,
        spec_ref_sha256: Option<String>,
        priority: Option<String>,
        idempotency_key: Option<String>,
    },
    WorkItemHandoff {
        identity: Identity,
        owner_user_id: Option<String>,
        work_item_id: Option<String>,
        title: Option<String>,
        delivery_owner: String,
        assignment_id: Option<String>,
        brief: String,
    },
    WorkItemUpdate {
        identity: Identity,
        work_item_id: String,
        title: Option<String>,
        spec_ref_name: Option<String>,
        spec_ref_sha256: Option<String>,
        clear_spec_ref: bool,
        delivery_owner: Option<String>,
        clear_delivery_owner: bool,
        priority: Option<String>,
        body: Option<String>,
        clear_body: bool,
    },
    WorkItemWait {
        identity: Identity,
        work_item_id: String,
        assignment: Option<String>,
        decision: Option<String>,
        condition_kind: Option<String>,
        condition_scope: Option<String>,
        after_ms: Option<String>,
        wait_reason: String,
    },
    WorkItemWaitWithdraw {
        identity: Identity,
        work_item_id: String,
    },
    WorkItemGet {
        identity: Identity,
        work_item_id: String,
    },
    WorkItemTrace {
        identity: Identity,
        work_item_id: String,
    },
    Attend {
        identity: Identity,
        high: bool,
    },
    Breathing {
        identity: Identity,
        target_kind: String,
        target_id: String,
    },
    Transcript {
        roles: Vec<String>,
        no_notices: bool,
        since: Option<String>,
        text: bool,
        identity: Identity,
        session: Option<String>,
        name: Option<String>,
        before: Option<String>,
        after: Option<String>,
        limit: Option<String>,
    },
    Toplines {
        identity: Identity,
        filters: ToplineFilters,
        tree: bool,
    },
    Topline {
        identity: Identity,
        selection: ToplineSelection,
    },
    ToplineMutation {
        identity: Identity,
        verb: String,
        params: Vec<(String, String)>,
    },
    DurableToplines {
        identity: Identity,
        state: Option<String>,
    },
    DurableTopline {
        identity: Identity,
        topline_id: String,
        history: bool,
    },
    WorkItemIcebox {
        identity: Identity,
        work_item_id: String,
        reason: String,
    },
    WorkItemReopen {
        identity: Identity,
        work_item_id: String,
    },
    WorkItemClose {
        identity: Identity,
        work_item_id: String,
        reason: Option<String>,
    },
    WorkItemFail {
        identity: Identity,
        work_item_id: String,
        reason: Option<String>,
    },
    Attest {
        identity: Identity,
        mementos: Vec<(String, String)>,
        assignment_id: String,
        kind: String,
        verdict: Option<String>,
        note: Option<String>,
        commit_refs: Option<Vec<serde_json::Value>>,
        artifact_id: Option<String>,
        content_sha256: Option<String>,
        wait_id: Option<String>,
        release_fact_kind: Option<String>,
        release_fact_scope: Option<String>,
        release_fact_principal_ref: Option<String>,
    },
    MementoSet {
        identity: Identity,
        record: String,
        name: String,
        values: Vec<String>,
        clear: bool,
    },
    Mementos {
        identity: Identity,
        record: String,
        history: bool,
        name: Option<String>,
        limit: Option<i64>,
        cursor: Option<String>,
    },
    Attests {
        identity: Identity,
        assignment_id: String,
    },
    CheckAttest {
        identity: Identity,
        attest_id: String,
    },
    AssignmentGet {
        identity: Identity,
        assignment_id: String,
        fact_id: Option<i64>,
    },
    Assignments {
        identity: Identity,
        target: Option<Target>,
        state: Option<String>,
    },
    CancelWake {
        identity: Identity,
        wake_id: String,
    },
    ResumeClaim {
        identity: Identity,
        session_key: String,
        turn_seq: i64,
    },
    SettleTurn {
        identity: Identity,
        session_key: String,
        turn_seq: String,
        outcome: String,
        reason: String,
        idempotency_key: String,
    },
    IdentityEdit {
        identity: Identity,
        idempotency_key: String,
        archetype: Option<String>,
        manifest: bool,
        operating_manual: bool,
        guidance: Option<String>,
        skill: Option<String>,
        remove: bool,
        content: Option<String>,
    },
    SubtreeGuidanceSet {
        identity: Identity,
        name: String,
        archetypes: Option<Vec<String>>,
        text: String,
    },
    SubtreeGuidanceWithdraw {
        identity: Identity,
        name: String,
    },
    SubtreeGuidanceShow {
        identity: Identity,
        session_key: Option<String>,
    },
    IdentityStatus {
        identity: Identity,
        archetype: Option<String>,
    },
    IdentityRelearn {
        identity: Identity,
        idempotency_key: String,
        action: Option<String>,
        source: Option<String>,
    },
    IdentityRepoint {
        identity: Identity,
        session_key: String,
        archetype: String,
    },
    Learn {
        identity: Identity,
        idempotency_key: String,
        name: String,
    },
    Unlearn {
        identity: Identity,
        idempotency_key: String,
        name: String,
    },
    KungfuList {
        identity: Identity,
    },
    KungfuSetup {
        identity: Identity,
        name: String,
    },
    SentinelEnable {
        identity: Identity,
        name: String,
    },
    SentinelDisable {
        identity: Identity,
        name: String,
    },
    SentinelList {
        identity: Identity,
    },
    SentinelEvents {
        identity: Identity,
    },
    SentinelPost {
        identity: Identity,
        event: String,
        key: String,
        details: Vec<String>,
    },
    SentinelSubscribe {
        identity: Identity,
        event: String,
        where_values: Vec<String>,
        mode: String,
        fallback_ms: Option<String>,
    },
    SentinelDemand {
        identity: Identity,
        prefixes: Vec<String>,
    },
    SentinelSubscriptions {
        identity: Identity,
    },
    SentinelUnsubscribe {
        identity: Identity,
        subscription_id: String,
    },
    IdentityApply {
        identity: Identity,
        session_key: Option<String>,
        all: bool,
    },
    Onboard {
        identity: Identity,
        owner_user_id: Option<String>,
        provider: String,
        api_key: bool,
        daemon_credential: bool,
        endpoint: Option<String>,
        provider_name: Option<String>,
        hostname: Option<String>,
        remote: Option<String>,
        account: Option<String>,
        label: Option<String>,
    },
    AddUser {
        identity: Identity,
        user_id: String,
        admin: bool,
    },
    ConfigGet {
        identity: Identity,
        setting: String,
        harness: Option<String>,
    },
    ConfigSet {
        identity: Identity,
        setting: String,
        value: String,
        harness: Option<String>,
    },
    HolderProdReport {
        identity: Identity,
        since: Option<i64>,
        until: Option<i64>,
    },
    HostEnvSet {
        identity: Identity,
        host: String,
        harness: String,
        name: String,
        value: String,
    },
    HostEnvList {
        identity: Identity,
        host: Option<String>,
        harness: Option<String>,
    },
    HostEnvUnset {
        identity: Identity,
        host: String,
        harness: String,
        name: String,
    },
    SentinelEnvSet {
        identity: Identity,
        host: Option<String>,
        sentinel: String,
        name: String,
        value: String,
    },
    SentinelEnvList {
        identity: Identity,
        host: Option<String>,
        sentinel: String,
    },
    SentinelEnvUnset {
        identity: Identity,
        host: Option<String>,
        sentinel: String,
        name: String,
    },
    HostToolchainSet {
        identity: Identity,
        host: String,
        dirs: Vec<String>,
    },
    SessionDiagnose {
        identity: Identity,
        session_key: String,
    },
    HarnessProcessSettle {
        identity: Identity,
        launch_id: String,
        adapter_key: String,
    },
    HarnessProcesses {
        identity: Identity,
    },
    UpdateClients {
        identity: Identity,
    },
    Assimilate(AssimilateArgs),
}

/// `topline`'s two selections. Assignment selection carries NO filters: the spec
/// scopes roster filters to the roster and `--under`, and assignment selection has
/// no filter surface at all. Making that a TYPE distinction rather than a runtime
/// check is deliberate — re-attaching filters to assignment mode is a compile
/// error, not a request that succeeds while quietly ignoring half of what was
/// asked (found in code review of the first cut, which sent filters the reader
/// then discarded).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ToplineSelection {
    Under {
        work_item_id: String,
        filters: ToplineFilters,
    },
    Assignments(Vec<String>),
}

/// Roster filters, identical for `toplines` and `topline --under`. They select
/// which authorized nodes APPEAR; they never change authorization, edge
/// derivation, or causal reachability.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ToplineFilters {
    pub origin: Option<String>,
    pub owner: Option<String>,
    pub state: Option<String>,
    pub quiet_over_ms: Option<String>,
    pub spec: Option<String>,
    pub spec_sha: Option<String>,
    pub session: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssimilateArgs {
    pub ssh_dest: String,
    pub identity: Identity,
    pub name: Option<String>,
    pub base_dir: String,
    pub harnesses: Vec<String>,
    pub catalog: HarnessCatalog,
    pub dry_run: bool,
}

const HARKLIGHT_MEMENTO_DEFINITION: &str = "A memento is a string an agent attaches to a message so it can track the message back to any internal data structure of its own. Example: a Progress message tracking a topline carries the topline's ID as a memento, so the agent can later find that Progress message by searching for the topline ID. Harklight stores mementos exactly as given and never interprets them. Only agents see them; people never do.";

const HELP_TEMPLATE: &str = r#"tightbeam — coordinate with other agent sessions in this org.

Gateway commands normally print JSON on stdout. Help, version, local
ceremonies and explicitly selected text formats can print human-readable
output. session-connect uses NDJSON. A nonzero exit reports failure or
refusal, usually with details on stderr.
Use tightbeam help <command> or tightbeam <command> --help for command help.

IDENTITY (for gateway commands):
  --as <role>          attribute the call to a bound role.
  --as-user <userId>   select the user on an organization credential. A session
                       credential always retains its authenticated agent actor.
  --as-process <name>  attribute the call to automation (cron, CI, a webhook).
                       Available with or without a session credential.
                       The name "tightbeam" is reserved. Individual commands
                       still apply their own identity and authority checks.
  A process without a session supplies --owner <userId> when creating owned
  work items, Toplines, or sessions. Ownership does not change its actor.
  No identity flag is needed with a session credential: calls and rows identify
  that agent, whether it holds zero, one, or several roles. Sessions can perform
  operator/admin actions without --as-user.
  Pass at most ONE explicit identity. It is who the call is attributed to, NOT
  the target of the call. With no flag, the CLI walks up from the current
  directory for .tightbeam-session and the gateway derives the identity from
  that session credential.

TARGET (for commands that take one — pass exactly one):
  --session <key>      this exact session incarnation
  --role <name>        the office; falls back to its owner's Main if unstaffed
  --user <id>          that human's Main

COMMANDS:
  gateway-version
      Read the selected gateway's version, build, sha, protocolVersion, and
      advertised features as JSON. Fields absent from the gateway reply are
      omitted. A discovery or request failure exits nonzero.
      Use --version for the local CLI version.
  wake (--session <key> | --role <name> | --user <id>) (--prompt "<text>" | --prompt-stdin)
       [--after 30s|5m|2h] [--at <epochMs>] [--cron "<schedule>"] [--assignment <id>] [--replace-queued]
       [--class fyi|status-query|input-needed|blocker|algedonic]
       [--prod-id <id>] [--wait-reason <reason>] [--key <idempotencyKey>]
      Condition wake:
        tightbeam wake (--session <key> | --role <name> | --user <id>)
          --when-fact <kind> [--when-scope <scope>]
          (--fallback-after 30s|5m|2h | --at <epochMs>)
          --wait-reason "<reason>" --prompt "<text>" [--key <idempotencyKey>]
      Dependency wait:
        tightbeam wake --session <holderSession> --assignment <assignmentId>
          --predicate '<JSON object>'
          (--fallback-after 30s|5m|2h | --at <epochMs>)
          --wait-reason "<reason>" --prompt "<continuation>" [--key <idempotencyKey>]
      Ready-now continuation:
        tightbeam wake --session <holderSession> --assignment <assignmentId>
          --after-turn --wait-reason "<reason>" --prompt "<continuation>" [--key <idempotencyKey>]
      --wait-reason explains why the wake was scheduled; --prompt says what to do.
      Other wake forms may also supply the same short, single-line reason.
      --cron uses five numeric fields in gateway local time, such as "*/30 * * * *".
      It repeats until cancel-wake. Lists, ranges and steps are supported.
      --assignment links a recurring wake to that assignment.
      Send a prompt to the selected target. Immediate = a direct message; with --after or
      --at = a scheduled wake that fires later. A wake ALWAYS carries a prompt —
      there is no content-free ping. This is how you DM or nudge another
      session (or yourself).
      --prompt-stdin reads the prompt from stdin, for text too long for one
      argument.
      Exit 0 means the wake is saved. When the gateway refuses or cannot be
      reached, the last line on stderr is one JSON object whose error.code says
      why. session_retired means the session and everyone who could stand in
      for it are gone, so sending again cannot help.
      --key makes a retry safe: the same caller sending the same key again gets
      the first wake's result, and the message arrives once. It applies to
      immediate wakes without --assignment and to the condition, dependency and
      after-turn forms below; other forms ignore it with a warning. Keys do
      not expire. On an immediate wake, a gateway too old to send a retired
      session's message on is refused with capability_missing; nothing is sent.
      A wake to a --session that has already retired goes to its nearest live
      parent, or its owner's Main, and opens by saying who it was first meant
      for. The response names both in redirectedFrom and redirectedTo. With no
      live successor the command fails with session_retired and sends nothing.
      This does not apply to --cron, --when-fact or --assignment wakes.
      An assignment on an immediate wake is a message reference, not a wait.
      A matching fact or fallback delivers a new notification turn.
      It never resumes or replays prior work. The fact stamp reports why the prompt arrived.
      --replace-queued requires --assignment and asks delivery to cancel only your own
      eligible queued messages to that assignment's holder.
      --prod-id replaces your older queued, undelivered prod with the same id to
      the same session; the newest prompt and delivery time win.
      The response lists withdrawn wakes in replacedWakeIds (empty when none).
      The accountable agent re-reads durable state and decides the next action.
      The fallback timer detects silence only; it does not select an action.
      A dependency predicate names conditions, optional bindings, and resolverRef.
      New fact, predicate, after-turn, and holder continuation waits require
      --wait-reason <reason> (one nonblank line).
      A timed wake to yourself can explicitly record an unlinked wait with --wait-reason.
      No necessity or verifier assignment is required. --after-turn captures the caller's running turn.
      --prompt is the caller's explicit instruction override.
      Tightbeam carries it without rewriting it.
      Ready prompt wakes can share a recipient turn, including when --class is
      omitted. The class orders and marks messages in the batch. A scheduled
      time controls when the wake becomes eligible for delivery.
      Immediate:
        tightbeam wake --role owner --prompt "check the next step" --as coder
      Immediate with an assignment reference:
        tightbeam wake --session agent:recipient:example --assignment <assignmentId> \
          --prompt "review is ready"
      Timed:
        tightbeam wake --session agent:coder:app --prompt "recheck the card" --after 5m --as coder
      Use this plain condition when you only need to be notified of completion;
      for other terminal outcomes, use a dependency wait on assignment.state.
      Condition:
        tightbeam wake --session <targetSession> --when-fact assignment-landed \
          --when-scope <assignmentId> --fallback-after 2h --wait-reason "Waiting for completion" --prompt "read the completed assignment"
      Dependency predicate example (resolverRef is a nested reference object):
        tightbeam wake --session <holderSession> --assignment <assignmentId> \
          --predicate '{"conditions":[{"fact":"assignment.state","op":"eq","value":"closed"}],
            "bindings":{"assignmentId":"<resolverId>"},
            "resolverRef":{"kind":"assignment","id":"<resolverId>"}}' \
          --fallback-after 2h --wait-reason "Waiting for the resolver" --prompt "read the resolver result"

  condition --kind <kind> [--scope <scope>] [--key <idempotencyKey>]
            [--payload '<JSON object>']
      RECORDS a fact. This is not a way to check for one: running it files the
      fact, and a filed fact cannot be retracted. Matching condition wakes
      receive the fact as a new notification turn; they never resume or replay
      prior work. To check whether a fact has been recorded, use fact-get.
      --payload is for gateway-defined structured facts with kind-specific
      validation. Omit it when filing an ordinary custom fact.

  fact-get --kind <kind> [--scope <scope>]
      Check whether a fact has been recorded. Read-only: it records nothing.
      Prints exists and the latest matching fact with its id, time (ts, epoch
      milliseconds), origin and payload. Without --scope, any scope matches.

  fact-demand [--kind-prefix <prefix>]...
      List distinct fact kinds and scopes demanded by pending condition waits.
  fact-producer-claim --producer <name> --kind <kind> [--kind <kind>]...
      --live-for 1s|5m|1h
      Advertise the exact fact kinds this producer serves for a bounded time.
      Repeating the claim replaces its kinds and renews its live period.
  fact-producers
      List producers that announced the fact kinds they serve and whether they
      are currently live. Built-in Tightbeam facts (such as assignment-landed)
      and facts agents file for each other are not listed.

  harness-health-observe-other --harness <harness> --host <host>
      --source-session <session> --description <text> --evidence-mode exact_error|probe_digest
      [--exact-error <text> | --output-digest <sha256>]
      --observed-state <text> --exact-probe <text> --recovery-condition <text>
      --not-known-class <text> [--observed-at <epochMs>] --valid-until <epochMs> --world-status PROVEN|UNKNOWN
      --redaction-confirmed --key <idempotencyKey>
      exact_error requires --exact-error; probe_digest requires --output-digest.
      --valid-until must be in the future at server acceptance.
      UNKNOWN requires --evidence-mode exact_error.
      Admit a redacted, bounded evidence observation for a not-yet-named failure.
  harness-health-resolve-other --harness <harness> --host <host> --incident <id>
      --observed-state <text> --exact-probe <text> --output-digest <sha256>
      --recovery-condition-digest <sha256> --cause <text> --key <idempotencyKey>
      [--observed-at <epochMs>] [--accepted-at <epochMs>] [--session <key>]
      Record a PROVEN recovery observation for the named open other incident.
      The recovery-condition digest must match the condition recorded on it.
  harness-health-review-other <incidentId>
      --outcome confirmed_other|reclassified|promotion_required [--named-class <class>]
      --cause <text> --key <idempotencyKey>
      Close the mandatory review for an other incident with a nonblank reason.
  harness-health-close-promotion <promotionId> --named-class <class>
      --spec-artifact <artifactId> --review-artifact <artifactId>
      --review-attest <attestId> --review-assignment <assignmentId> --candidate-commit <commit> --key <idempotencyKey>
      Close a recurrence promotion after the Gateway verifies canonical provenance.
  harness-health-evidence-other <incidentId>
      Read exact retained evidence as the authorized source, custodian, owner, or admin.
  harness-health-retry <incidentId>
      Run the existing recovery probe now for an open usage-limit incident.

  rule set --role <name> --file <toml>
  rule withdraw --role <name> --name <rule>
  rule show [--role <name>] [--session <key>]

  artifact-record --kind spec|report|doc|data|other --title <title> --path <originPath>
                  [--description <text>] [--work-item <workItemId>] [--sha256 <hex>]
                  [--produced-by-assignment <assignmentId>] [--content-base64 <bytes>] [--allow-unpinned]
      Pin a file's bytes. At capacity, --allow-unpinned explicitly records a pointer instead.
  artifacts [--work-item <workItemId>] [--session <key>]
      List artifact rows matching every supplied exact filter.
  harklight-connect <name> [--server <https-origin>] [--ca-file <pem-file>]
      Connect your Tightbeam user to Harklight. Open the displayed link to approve it.
      With no --server, connects to Harklight Hosted. No gateway restart is needed.
  harklight-default (<name> | --clear | --ambient)
      Choose a named connection, use --ambient for the gateway’s original connection,
      or use --clear to go back to the installation default.
      Existing conversations and operations keep their connection.
  harklight-agent <args>...
      Run the Harklight Agent bundled with this Tightbeam, for example to connect
      an account. A source build runs the harklight-agent on PATH.
      Without HARKLIGHT_IDENTITY_DIR or --identity-dir it uses the identity and state
      directories under <base-dir>/harklight, as the gateway does; HARKLIGHT_AGENT_STATE_DIR
      still sets the state directory. Run `tightbeam harklight-agent --help` for its commands.
  harklight-revise --message <id> [--memento <value>]... [--clear-mementos] [--account <name> | --ambient] --base-revision <n> [--title <text>]
      [--body <text>] [--choices-json <array>] [--clear-choices] [--session <handle>] [--in-reply-to <entry-id>]
      Bare item IDs use the installation default. Use --account <name> for a named connection or --ambient for the gateway's original connection.
      Original send-operation UUIDs and explicit handles use their saved account.
      For a message with no Tightbeam send record, --session <handle> names
      its Harklight session. Harklight decides whether the revision is allowed.
      {{HARKLIGHT_MEMENTOS}}
      Omission keeps mementos; repeated --memento values replace them; --clear-mementos clears them.
      A memento-only edit may omit --title; other visible edits still require it.
  harklight-retract --message <id> [--account <name> | --ambient] [--session <handle>] [--in-reply-to <entry-id>]
      Bare item IDs use the installation default. Use --account <name> for a named connection or --ambient for the gateway's original connection.
      Original send-operation UUIDs and explicit handles use their saved account.
      For a message Tightbeam has no send record for, --session <handle> names its
      Harklight session and the change is passed to Harklight with no wake or
      subscription effect. Harklight decides whether the change is allowed.
  harklight-progress --message <id> [--memento <value>]... [--clear-mementos] [--account <name> | --ambient] [--percent <0..100> --stage <label> [--note <text>]]
      [--progress-plan-json <object>] [--blocked <reason>] [--next-update-due <when>]
      Bare item IDs use the installation default. Use --account <name> for a named connection or --ambient for the gateway's original connection.
      Original send-operation UUIDs and explicit handles use their saved account.
      Update a Progress message in place, preserving its reply thread.
      Omit --percent and --stage to edit only the plan with --progress-plan-json.
      Use null to clear steps or current_step, or omit a member to keep it.
      --blocked marks Progress as blocked and shows the reason. It can be used
      with --next-update-due.
      --next-update-due accepts an RFC 3339 time or a duration such as 45m, 6h or
      2d. A plan-only edit without a due time keeps its existing deadline.
      An ordinary Progress report without a due time defaults to one day.
      If it is below 100% and not updated by then, a reminder arrives as a wake.
      {{HARKLIGHT_MEMENTOS}}
      Omission keeps mementos; repeated --memento values replace them; --clear-mementos clears them.
      A memento-only edit may omit --percent and --stage and keeps the current report.
  harklight-settle (--message <id> [--account <name> | --ambient] [--op-id <key>] | --op-id <key>)
      Bare item IDs use the installation default. Use --account <name> for a named connection or --ambient for the gateway's original connection.
      Original send-operation UUIDs and explicit handles use their saved account.
      Settle one unresolved Harklight operation using its saved request and original operation ID.
      For an unresolved send without a server item ID, use its returned opId.
      Use --op-id for a paused handoff receipt from your own dispatched turn.
      For a message Tightbeam has no record for, --op-id <key> names the Harklight
      send or change to retry; the retry has no wake or subscription effect.
      For a native reply or result, retry the original native command with its returned opId.
  harklight-listener-restore --handle <handle>
      Restore this session's Gateway-managed listener on its existing delivery route.
  harklight-follow (--message <id> [--account <name> | --ambient] | --handle <handle>)
      Bare item IDs use the installation default. Use --account <name> for a named connection or --ambient for the gateway's original connection.
      Original send-operation UUIDs and explicit handles use their saved account.
      Follow a message or conversation sent through Tightbeam.
  harklight-retry (--all | --message <id> [--account <name> | --ambient] | --session <handle>)
      Bare item IDs use the installation default. Use --account <name> for a named connection or --ambient for the gateway's original connection.
      Original send-operation UUIDs and explicit handles use their saved account.
      Retry the bounded listener start for unavailable unanswered conversations.
      Use --session to resume a paused feed from its last saved checkpoint.
  harklight-show --message <id> [--account <name> | --ambient] [--chat]
      Bare item IDs use the installation default. Use --account <name> for a named connection or --ambient for the gateway's original connection.
      Original send-operation UUIDs and explicit handles use their saved account.
      Open a message you sent, or with --chat its chat, on the user's Harklight app.
      The result names the device and says whether it was sent or is held for it.
  harklight-focus
      Show what the user is looking at in Harklight right now and when it last changed.
  harklight-focus-subscribe
      Receive a wake each time the user's Harklight focus changes, for 30 minutes.
      Run it again to restart the 30 minutes. Usually run at the user's request.
  harklight-read --handle <handle>
      Read Harklight entries delivered to this session.
  harklight-ack --handle <handle> --event <id>
      With Agent 0.2, confirm handoff of a person chat or answer delivered to this session.
      Closed lifecycle notices can be read without acknowledgment.
  harklight-reply --handle <handle> --request <id> --in-reply-to <event>
      --body <text> [--op-id <uuid>]
      Reply to a delivered Harklight person chat. If uncertain, retry with unchanged inputs
      and the operation ID returned in the response.
  harklight-result --handle <handle> --request <id> --in-reply-to <event>
      --status received|applied|refused [--op-id <uuid>]
      Report what happened to a delivered Harklight answer. If uncertain, retry with
      unchanged inputs and the operation ID returned in the response.
  people-send --json '<object>'
      Queue a message. Omitted or empty addresses use the work-item owner.
  people-update --json '<object>'
      Update a conversation at its current revision.
  people-reply --json '<object>'
      Reply to everyone, optionally mentioning one address.
  people-withdraw --json '<object>'
      Withdraw a conversation as its sender.
  people-status --json '<object>'
      Read delivery status, waiting records and per-address outcomes.
  people-collect --json '<object>'
      Collect waiting operations using the configured relay session.
  people-report --json '<object>'
      Report the outcome of a collected operation.
  people-event --json '<object>'
      Submit a stable inbound event.
  people-wait --json '<object>'
      Wait for eligible operations as the relay, up to timeout_ms (default 15000, max 20000).
  people-lookup --json '<object>'
      Read the neutral conversation and its delivered revision mappings as the relay.
  harklight-capture --session <sessionKey>
      Accept one Harklight Agent v1 capture object from stdin.
  harklight-send --session new|<handle> --sender-id <id> --title <text> [--account <name>]
      [--type fyi|request|progress] [--kind blocker|success]
      [--importance low|normal|high|now] [--ask <text>] [--stake <text>] [--by-when <RFC3339>]
      [--thread <value>] [--display-name <text>]
      [--reply] [--supersedes <id>]... [--memento <value>]...
      [--body <text>] [--choices-json <array>] [--choice-groups-json <array>]
      [--files-json <array>] [--answer-ui <path>]
      [--vendor-session-id <id>] [--decision-request-id <dr_id>] [--filing-wake-id <wake_id>]
      [--progress <0..100> --progress-stage <label> [--progress-note <text>]]
      [--progress-plan-json <object>] [--blocked <reason>] [--next-update-due <when>]
      A new conversation without --account uses TIGHTBEAM_HARKLIGHT_DEFAULT_ACCOUNT
      when configured, or the gateway's own connection otherwise.
      An existing conversation uses its saved account.
      The sending session's display name appears to recipients. Use --display-name
      to override it for this message. The sender ID and account stay the same.
      --type is required unless --progress is supplied.
      Use --type progress with --progress, or supply --progress to infer the type.
      --blocked marks Progress as blocked and shows the reason. It can be used
      with --next-update-due.
      Use --ask for a short summary of what the user requested that led to this message.
      Tightbeam passes the text to Harklight unchanged.
      For Progress, --next-update-due says when you will update it next: an RFC 3339
      time or a duration from now such as 45m, 6h or 2d. Harklight's default is one
      day. If it is below 100% and not updated by then, a reminder arrives as a wake.
      Add --reply to request Chat on the session route where Harklight supports it.
      Harklight decides which types, kinds, choices, and answer UI it accepts with progress.
      FYI offers an Acknowledged checkmark; request needs a choice, --reply, or --answer-ui. Importance is
      your view; Harklight's ranking decides the priority the recipient sees.
      Correct and resend only after a definite refusal;
      settle an uncertain send with the same operation.
      --answer-ui passes the UI/1 document path unchanged; keep its image files in --files-json.
      --choice-groups-json asks several questions in one request (it also counts as a choice),
      as a JSON array of groups:
      [{"id":"day","question":"Which day?","choices":["Tuesday","Thursday"]}, ...]; choices may
      also be {"id","label"} objects. Harklight adds Other to every group. The person must answer
      every group before submitting, and the answer has one entry per group (outcome kind groups);
      the person may instead write one reply to the whole message. Grouped questions stand alone:
      don't combine them with --choices-json, --reply or --answer-ui. If the send is refused with
      reason grouped_choices_unsupported (the person's devices or the Server cannot show grouped
      questions), send each question as its own request message.
      Use blocker when the recipient must act before work can continue, or success when work finished,
      shipped, or otherwise succeeded.
      A decision request id durably associates the send with its originating briefing.
      --account sends on a named Harklight connection configured for the gateway; without it,
      a new conversation uses the default connection and an existing one keeps its own.
      Later commands for the message or conversation use its connection without --account.
      {{HARKLIGHT_MEMENTOS}}
      Repeat --memento <value> to attach exact ordered strings; omission supplies none.
      --thread marks the messages about one idea or piece of work. Make one UUID for it and pass that
      value on every message about it, with the same sender ID; use a new value for a new idea. The
      message keeps it when revised, updated or answered. It is passed to Harklight unchanged.
      Without --thread, Harklight assigns one: the output shows it as thread, with a thread_reminder
      to pass it on follow-ups.
  harklight-briefings-catchup [--limit <count>] [--rule <name>]
      Reconcile all of your open decision requests, stage every disposition, and
      admit at most the requested number of uncovered briefings (default: stage only).
  artifact-content-fetch <artifactId>
      Fetch pinned, captured, or archived bytes as contentBase64 with contentSha256 and contentSize.
      Archived reads report their source and hash status. The original path is never read.
  artifact-content-promote <artifactId>
      Copy a verified legacy capture into the pinned store.
  artifact-content-tombstone <sha256> --reason <text>
      Atomically replace a known blob with an audit tombstone; repeated calls keep its first reason.
      Affects every artifact sharing the blob. Re-capturing the content restores its bytes.
  artifact-content-capacity
      Read the store's used, staged, free, and effective limit bytes.
  workspace-cleanup status [--session <key>]
      Show owner-scoped retired workspace cleanup state, blockers and archive location.
  workspace-cleanup retry --session <key>
      Requeue cleanup as the session owner or an admin. All hold and acknowledgement checks run again.
  workspace-cleanup release --session <key> --reason <text>
      Record, as the session owner or an admin, that this cleanup was done outside Tightbeam.
      Tightbeam stops working on it and touches no files; status shows it as released.
      Refused while in-workspace artifact records still point into its workspace or archive.
  memento-set --record <kind>:<id> --name <name> (--value <value>... | --clear)
      Set a declared record value and retain its history.
  mementos --record <kind>:<id> [--history] [--name <name>]
      [--limit <count>] [--cursor <cursor>]
      Read current declared values or their ordered history.

  spawn --display "<name>" [--name <role>] [--archetype <a>] [--owner <userId>]
        [--harness {{HARNESSES_PIPE}}] [--model <model>] [--effort <level>]
        [--context <variant>] [--host <host>] [--work-item <workItemId>]
        [--account <accountId>] [--key <idempotencyKey>]
      Hire a new session (a worker). --display is its human label; --name
      registers a role bound to the new session — do NOT confuse it with --as,
      which is YOUR identity. --key makes the spawn idempotent
      (same key returns the same session). Omitted fields inherit the
      archetype's defaults.
        tightbeam spawn --display "Code reviewer" --name reviewer-code:x \
          --harness {{EXAMPLE_HARNESS}} --model <catalog-model> --effort <level> \
          --as orchestrator:news
      --host picks a machine WITHIN the archetype's allowed set (see list's
      archetypes/hosts); omitted, the archetype's default placement applies.
      A model is named by FIELDS, never one packed string: --model is the
      model itself, --effort its reasoning level, --context the vendor's
      context-window variant when it offers more than one. All must come from
      list's model catalog — never invent one.
      --account pins the session to one provider account (see `accounts list`
      and `capacity`); the account supplies the harness and host when they are
      not named. Needs provider accounts enabled on the gateway.

  list
      Show the sessions you can address (with handles + provenance), the
      org's shape — archetypes (with allowed hosts), known hosts, and the
      valid model catalog per harness — and, for admins, pending devices.
      Active cron schedules appear in recurringWakes with their schedule and
      root wakeId for cancel-wake. Ordinary pending prompts appear in wakes.
      With provider accounts, each session's account shows the account its
      turns run on: id, label, and pinned (true when a pin chose it).
        tightbeam list --as orchestrator:news

  session-reparent --session <key> --parent <key> [--assignment <id>] --key <key>
      Correct one custom session's parent and its current held assignments.

  session-custody-transfer --from <source> --to <successor> [--parent <parent>] --key <key>
      Transfer current assignment and notice custody as the owner.

  session-po-set --session <key> --po-role <role> --key <key>
      Explicitly associate an exact session with its addressed product-owner role.

  role-bind --role <name> --session <key>
      Move one office to an active session. The gateway applies its existing
      role-binding authorization.

  session-rename --session <key> --display-name <label>
      Change a session's display name without changing its stable session key.

  decision-watch --as-user <userId>

  capacity [show] [--account <accountId>] [--refresh] [--json]
      Show usage, reset times, reading freshness and subscription status.
      Authenticated sessions can read capacity from their worktree.
      --refresh waits for a fresh reading subject to provider availability.
      capacity history --account <accountId> [--json]
      capacity forecast [--account <accountId>] [--json]
      capacity health [--json]
      capacity watch [--account <accountId>] [--json]
      Watch prints an initial snapshot and live updates, then rebuilds after reconnect.
      With --json, watch prints one JSON value per line.

  session-connect --session <sessionKey> [--as-user <userId> | --as-process <name>]
      Run the persistent NDJSON stdin/stdout connection for one selected session.
      Its initial snapshot includes existing wake prompts and delivery status.
      Organization credentials require exactly one of --as-user or --as-process.
      --as-user selects read visibility; --as-process uses the credential's
      default read principal and records sends as process:<name>. Session
      credentials need no identity flag and record sends as their own agent.

  retire --session <key> [--keep-open-descendants] [--acknowledge-loss] [--dry-run] [--key <idempotencyKey>]
      End a session deliberately. Open work or role bindings below it refuse by default;
      --keep-open-descendants preserves those sessions under an active parent.
      A retire removes the named session and every active descendant under it that holds no
      open assignment or role, even with --keep-open-descendants. --dry-run changes nothing and
      lists every session that would be retired (key, name, and what its workspace scan finds),
      every session that would be kept, and whether --keep-open-descendants is required.
      Removing a retired session's workspace is held while it holds git work no durable
      remote has: commits on no remote ref (a remote whose URL is inside the workdir does not
      count), stashes, uncommitted or untracked changes, in work trees and bare repositories.
      The Git scan uses locally fetched remote-tracking refs. Run git fetch --prune first: missing
      refs can cause a hold, and stale refs can hide work after remote deletion or rewriting.
      Create a branch or tag for any reflog-only commit you want reviewed by the scan.
      Unrecorded work outside Git is archived within the configured limits and free-space
      reserve. Regenerable caches and build outputs can be removed. Over-budget work stays
      in place, with held paths, counts, and sizes. The result gives each session's archive
      location. Run `retire --session <key>` again to read the held state. Preserve it with
      artifact-record or a copy to shared storage, or pass --acknowledge-loss to accept
      removal of the listed contents. Changed work holds again.
  retire-withdraw --session <key> --reason <text>
      Withdraw a pending retirement for the selected session.

  tune --session <key>
       (--harness <harness> [--model <model>] [--effort <level>] [--context <variant>] |
        --model <model> [--effort <level>] [--context <variant>] |
        --effort <level> | --fast on|off | --host <host> |
        --account <accountId>|none)
      Change one runtime control on an existing session. Model identity remains
      separate fields. Same-harness model, effort, and Fast changes preserve the
      engine conversation. A harness change keeps the Tightbeam session, role,
      assignments and graph position. By default it leaves the transcript visible
      and sends a bounded handoff from the prior conversation on the first turn
      in the new harness. The applied result's legacy engineContext value "reset"
      refers to replacing the harness-native session. conversationHandoff reports
      "first_turn" or, under the legacy configuration, "session_guidance".
      A busy session can queue a harness change until the turn ends. Fast is
      ephemeral and uses only the resident adapter's live advertised option;
      unsupported sessions refuse it. Naming the resident harness again is a
      refusal: omit --harness for a same-harness model change. --host moves the
      session workdir to an allowed host and keeps the Tightbeam session.
      --account pins the session to a provider account on its harness and host;
      its next turn runs there with the same conversation. A pinned session is
      never switched away automatically. --account none returns it to the
      account serving its harness on its host. Read `capacity` to find an
      account with room, then pin to rebalance.

  work-item-create --title "<title>" [--spec-ref <name> --spec-sha256 <hex>]
                   [--priority <0..8>] [--key <idempotencyKey>] [--owner <userId>]
                   [--memento <name=value>]...
      File a work item. Unrouted, it becomes YOUR problem on a deadline: file
      it, then route it (assign/dispatch) or icebox it. --key makes create
      idempotent (same key returns the same item).
  work-item-handoff (--work-item <workItemId> | --title "<title>")
                    --delivery-owner <sessionKey> --brief "<text>" [--assignment <assignmentId>]
      Set the delivery owner and send the brief atomically with an open
      coordination card for that owner. Reuse an open card on the item, or
      select it explicitly with --assignment <assignmentId>. Closed and
      iceboxed items do not receive a card.
  work-item-update <workItemId> [--title "<title>"] [--spec-ref <name>]
                   [--spec-sha256 <hex>] [--clear-spec-ref] [--delivery-owner <sessionKey> | --clear-delivery-owner] [--priority <0..8>]
      Patch an item's title, governing spec, delivery owner, or priority. Omitted fields
      stay unchanged; --clear-spec-ref clears both spec-ref fields. Open cards
      inherit priority changes.
      Body-only forms: --body <text>, --body=<text>, or --clear-body. A body
      update replaces the whole text; --clear-body removes it.
  work-item-wait <workItemId> (--assignment <id>|--decision <id>|--when-fact <kind> --when-scope <scope>)
      [--fallback-after <duration>] --wait-reason "<short reason>"
      Fallback is required for events and optional for assignment or decision targets.
      Quiet only bare-item reminders until this recorded dependency ends.
      Inspect the wait with work-item-get; recording another target replaces it.
  work-item-wait-withdraw <workItemId>
  work-item-get <workItemId>
  work-item-trace <workItemId>
  attend [--high]
      Elect the attention tier of the reply you are about to give, during your
      own turn. --high marks it high; without the flag it is normal, which is
      also what electing nothing gives you. Those two, no others: `low` is in
      the same vocabulary but is the substrate's election over its own ambient
      notices, never something a reply asks for.
  breathing session|assignment|work-item <id>
      Compute physical breathing from one durable snapshot. Both answers exit 0.
  transcript (--session <key> | --name <displayName>)
             [--before <messageId> | --after <messageId>] [--limit <n>]
             [--role <role,...>] [--no-notices] [--since <time>] [--format json|text]
      Read a session's conversation from the substrate's own rows. --name is a
      LOOKUP: it returns candidate sessions to choose from, never content.
      No cursor reads the tail (newest first page, shown oldest-first); page
      back with --before <oldestId> and catch up with --after <newestId>, both
      ids the previous response handed you. --limit defaults to 50, caps at 500.
      Recover with --no-notices --format text; --role assistant reads just replies. --role repeats or
      accepts commas (user, assistant, system, tool). --no-notices hides process
      user notices and batches with only process-authored included members;
      mixed agent batches stay. Filters apply before limit and paging.
      --since accepts ISO 8601 with timezone or durations (30m, 2h, 1d).
      JSON is the default. Text includes UTC headers and paging cursors.
      Filters require gateway capability transcript-filters-v1; older gateways
      fail clearly. Text alone also works with older gateways.
  execution-map [--origin user|session|all] [--owner <userId>] [--state <state>]
           [--quiet-over <duration>] [--spec <name> [--spec-sha <sha>]]
           [--session <key>] [--tree]
      The work telemetry the substrate already knows: every work item you can
      see, with its assignment/job/attest/turn counts, who holds it, whether
      anything is running, and how long it has been quiet. --tree renders the
      causal forest instead of a flat roster. Parent edges are derived from the
      turn that was RUNNING when each item was created, so they record
      concurrency, not proven causality — every node states its own
      epistemic status (linked, from_turn, no_turn_observed, unrecorded).
      No percentages and no completion estimates: the rows do not support them.
        tightbeam execution-map --origin user --state open --as-user sample-user
        tightbeam execution-map --quiet-over 2h --as-user sample-user
  execution-map-select (--under <workItemId> [roster filters] | --assignments <id,...>)
      --under walks one item's causal subtree (the anchor plus its visible
      linked descendants). --assignments names an explicit assignment set and
      reports the items they resolve to; an assignment belonging to no item
      comes back in noItem rather than being silently dropped.
        tightbeam execution-map-select --under wi_abc123 --as-user sample-user
  toplines [--state open|closed|all]
      List your visible durable Toplines.
  topline <toplineId> [--history]
      Read one visible durable Topline; --history includes its event history.
  topline-create --title <text> --key <idempotencyKey> [--owner <userId>]
  topline-update <toplineId> --title <text> --reason <text> --key <idempotencyKey>
  topline-close <toplineId> --reason <text> --key <idempotencyKey>
  topline-reopen <toplineId> --reason <text> --key <idempotencyKey>
  topline-link-work <toplineId> <workItemId> --reason <text> --key <idempotencyKey>
  topline-unlink-work <membershipId> --reason <text> --key <idempotencyKey>
  topline-concern-create <toplineId> --title <text> --key <idempotencyKey>
  topline-concern-link-work <concernId> <workItemId> --reason <text> --key <idempotencyKey>
  topline-concern-unlink-work <concernId> <workItemId> --reason <text> --key <idempotencyKey>
  topline-work-leave-unlinked <workItemId> --reason <text> --key <idempotencyKey>
  topline-placement-list [--state pending|resolved|all]
  work-item-icebox <workItemId> --reason <text>
      Shelve an unstaffed item (open → iceboxed). Requires zero open
      assignments; records the reason; work-item-reopen resumes it.
  work-item-reopen <workItemId>
  work-item-close <workItemId> [--reason completed|canceled|superseded]
      Conclude an item (→ closed). Requires zero open assignments.
  work-item-fail <workItemId> [--reason <text>]
      Rule an item failed (→ failed). Requires zero open assignments.
      --reason is recorded on the item.

  assign --subject "<work>" (--session <key> | --role <name>) [--owner <user>]
         [--key <key>] [--work-item <workItemId>]
         [--reviews <assignmentId>] [--effect-kind <kind>]
         [--files '["lib/a.ex","test/a_test.exs"]'] [--succeeds <assignmentId>]
         [--parent-assignment <assignmentId>] [--memento <name=value>]...
      Open an obligation held by a session; a work item is the durable thread
      across assignments. --files is an advisory suggestion that others can see;
      it reserves no path and does not limit the assignment's work.
      --parent-assignment explicitly links an open assignment held by the opener.
      It takes precedence over the current turn or delivered batch evidence.
      An invalid explicit parent leaves the new assignment unlinked, without refusal.
  dispatch (--to <sessionKey> | --holder <sessionKey>) --subject "<work>"
           --brief "<text>" [--work-item <workItemId>]
           [--effect-kind <kind>] [--workdir-root <relativePath>] [--key <key>]
           [--succeeds <assignmentId>] [--parent-assignment <assignmentId>] [--owner <user>]
           [--memento <name=value>]...
      Atomically open an assignment and wake its holder with the brief.
      --parent-assignment explicitly links an open assignment held by the opener.
      It takes precedence over the current turn or delivered batch evidence.
      An invalid explicit parent leaves the new assignment unlinked, without refusal.
      For assign/dispatch without a work item, an external process supplies
      --owner <user> for notices. Session callers retain their own attribution.
  ask (--session <key> | --role <name> | --user <id>) --question <text> [--about <assignment>]
  answer --request <dr_id> --answer <text>
  return --request <dr_id> --reason <text>
  operator-ask --question <q> [--project <product>] (--assignment <asgId> | --work-item <wiId>)
               [--note <t>] [--options a,b,c] [--deadline <dur>] [--supersedes <dr_id>]
      File an owner-scoped operator decision request linked to existing work.
      --project optionally records the product name for display.
  operator-rule <dr_id> (--decision <label> | --response <text>)
                [--rationale <text>]
      Record the operator's resolution. A session that presented the request runs it
      only on the operator's explicit delegation, quoted in --rationale.
      A non-owner caller receives a warning naming the request owner; the ruling proceeds.
  operator-rule <dr_id> --decision <exact label> --as-process <allowlisted relay>
                --harklight-message <id> --harklight-revision <rev>
                --harklight-answered-at <UTC time>
      Record a coordinator-hold choice an allowlisted relay program passed on from
      a Harklight answer. Tightbeam writes the rationale naming the program.
  operator-withdraw <dr_id> --reason <text>
      Withdraw an operator decision request as its owner or original asker.
  decision-requests-catchup --as-user <id> [--limit <1..100>] [--cursor '<nextCursor JSON>']
      Page open coordinator holds for the selected owner. Pass nextCursor verbatim
      as one argument. A null nextCursor means the page exhausted the visible rows.
  decision-requests [--status open|ruled|consumed|withdrawn|superseded|returned|all]
      List decision requests visible to your principal.
  decision-request --request <decisionRequestId>
      Read one decision request by complete id.
  assignment-stop-turn <assignmentId> --reason "<why>"
      Stop the current turn only when you opened that assignment.
  cancel-turn --session <key>
      Stop a running turn in a session owned by that user.
  revoke-assignment <assignmentId> --reason "..."
      Revoke when the assignment handler already authorizes your principal.
      A non-owner caller receives a warning naming the work owner; revocation proceeds.
  assignment-opener-accept <assignmentId> [--to <sessionKey>]
      Accept opener duty for one open assignment whose opener retired.
      The assignment stays open. The successor is you, or the named session.
  reopen-assignment <assignmentId> --reason <reason>
      Reopen an authorized closed assignment and record the reason.
      A non-owner caller receives a warning naming the work owner; reopening proceeds.
  repair-assignment <assignmentId> --action tune|restart|rerun|resume|relaunch --key <key>
      [--model <model> [--effort <tier>] [--context <window>]]
      [--outcome not-completed] [--turn <seq>]
      Repair a failed or never-launched holder without revoking its work.
      tune also requires --model; rerun requires --outcome not-completed.
  assignment-commitref-correct <assignmentId>
      --commit-refs '[{"repo":"host:/repo","remote":"<origin>",
                       "ref":"refs/heads/main","commit":"<sha>"}]'
      --evidence <artifactId> --reason "..." --key <idempotencyKey>
      Append one canonical commitRef correction to a CLOSED historical
      assignment. This does not create an attest, change the assignment outcome,
      or rewrite lifecycle history.
  attest <assignmentId> --kind progress|completion|cannot-proceed|verdict
      [--commit-refs '[{"repo":"host:/abs/path","commit":"<commit>"}]']
      [--note "..."]
      Verdict: --verdict <kind> [--artifact <artifactId> --sha256 <hash>] [--wait <wakeId>]
         [--release-fact-kind <kind> --release-fact-scope <scope>
          --release-fact-principal-ref <principal>]
      The verdict options apply only to --kind verdict.
      File against an assignment. Verdicts on review cards require the review
      holder; producer-card verdicts may be filed by any session or user.
      cannot-proceed requires a one-line --note, keeps the assignment open,
      and accepts the three release-fact flags only as one complete tuple.
      The release-fact flags apply only to --kind cannot-proceed.
  attests <assignmentId>
      List every attest filed against an assignment.
  check-attest <attestId>
      Check the files recorded on an attest's assignment and attached artifact,
      and the absolute paths written in its note.
  assignment-get <assignmentId> [--fact-id <id>]
      Read the assignment's current cannot-proceed release tuple and state. When
      --fact-id is supplied, also read that existing fact and report the stored
      tuple predicate, current eligibility, and any recorded settlement.
  assignments [--session <key> | --role <name>] [--state open|closed|all]
      List assignments (open by default).

  cancel-wake <wakeId>
      Request withdrawal of a pending wake by id. Read canceled to learn
      whether withdrawal took effect. Use the root wake id for a cron schedule.

  resume-claim --session <key> --seq <positiveTurnSeq>
      Retry the exact readable claim hold for a turn with no assignment.
  settle-turn --session <key> --seq <turnSeq> --outcome cancel|fail
              --reason <text> --key <idempotencyKey>
      Settle one proven-stale running turn. This command never
      interrupts a live task; use cancel-turn for a live task.

  kungfu list
      List the kungfu bundles shipped with this Tightbeam build and each
      bundle's declared root archetype.

  kungfu setup <bundle>
      Show a learned bundle's setup text and what remains before each sentinel
      it declares runs on this gateway's host. Changes nothing.

  sentinel list
      List learned sentinels on this gateway's host: state, required setting
      names, missing names and the running command's SHA-256.
  sentinel events
      List the event names, descriptions and declared detail descriptions as JSON.
  sentinel post --event <event> --key <key> --detail <name=value>...
      Record one declared event. Repeat --detail once for each declared detail.
  sentinel subscribe --event <event> [--where <name=value>...]
                    [--mode once|standing] [--fallback-after <duration>]
      Subscribe this session to an event. Repeated values for one detail are
      alternatives; different details must all match. With no --where, every
      event of that name matches.
      Use --mode once for a single event, optionally with --fallback-after <duration>.
      Omitted mode means standing; standing subscriptions do not accept fallback.
  sentinel demand [--kind-prefix <prefix>]...
      List distinct open kind/filter interests without subscriber information.
  sentinel subscriptions
      List this session's active event subscriptions.
  sentinel unsubscribe <id>
      End a subscription and withdraw its retractable pending wakes.

  identity current
      Print this session's key without printing its bearer credential.

  subtree-guidance set <name> [--archetype <a,b>] [--file <path>]
      Write a guidance entry, as the calling session, for the sessions below it
      in the org. Without --file the Markdown text is read from stdin. Without
      --archetype the entry applies to every descendant; with a comma-separated
      archetype list it applies only to descendants of exactly those
      archetypes. Reusing a name replaces that entry. The entry joins each
      affected descendant's served guidance immediately and changed sessions
      that are started receive the update as a prompt.
  subtree-guidance withdraw <name>
      Remove the calling session's entry of that name. Affected descendants'
      guidance updates immediately and changed started sessions are told.
  subtree-guidance show [--session <key>]
      Print the subtree guidance entries a session wrote and the section that
      currently applies to it, exactly as served. Defaults to the calling
      session.

  ADMIN (available to admin-owned sessions without an identity flag):
  identity edit <archetype> [--manifest | --skill <name> [--rm]] [--key <idempotencyKey>]
                [--file <path>]
      Edit the served identity. Without --file, content is read from stdin.
  identity edit --guidance <name> [--file <path>] [--key <idempotencyKey>]
      Replace the whole guidance/<name>.md file used by #include and publish
      it through the same mechanism as --operating-manual. Without --file,
      read stdin. Reverse an edit by publishing the previous text the same way.
  identity edit --operating-manual [--file <path>] [--key <idempotencyKey>]
      Replace the org's shared guidance/operating-manual.md, which every
      archetype includes, flat or kungfu-qualified, and publish it. The file
      is the whole manual, not a fragment. To reverse an edit, publish the
      previous text the same way. `identity status <archetype>` shows the
      guidance each archetype is now served.
  identity relearn [<github-source> | --abort | --resolve] [--key <idempotencyKey>]
      Re-import and merge the neutral seed plus every learned kungfu bundle;
      resolve or abort a conflict. A bundle learned from GitHub is fetched again
      at its recorded ref; name a <github-source> to move that bundle to a new
      ref or repository. kungfuSources in the result lists each GitHub bundle's
      commit, and why any could not be fetched and was kept as it was.
  identity repoint <retired-session> <archetype>
      Repoint a retired session row to an installed archetype.
  learn <bundle | github-source> [--key <idempotencyKey>]
      Install a kungfu bundle: one shipped with Tightbeam under priv/kungfu/, by
      name, or one hosted on GitHub, public or private. A <github-source> is
      owner/repo, owner/repo/path for a bundle in a subfolder, or the same as an
      https://github.com/ URL, with an optional @tag, @branch or @commit. The
      gateway's host fetches it with its own GitHub sign-in (see onboard github).
      Learning an installed bundle is a no-op.
  unlearn <bundle> [--key <idempotencyKey>]
      Remove a learned kungfu bundle by its committed receipt, with its
      sentinels' state and settings.
  sentinel enable <sentinel>
  sentinel disable <sentinel>
      Start or stop a sentinel on this gateway's host and keep it so across
      restarts. Name it <bundle>/<name>, or by bare name when only one bundle
      declares it. Enable refuses while a required setting is missing.
  identity status [<archetype>]
      Report the live revision, session revisions, staleness, and conflicts. A
      session's identityRevision is the revision its Tightbeam skill files were
      last written from, not the revision any running context loaded.
  identity apply (<session> | --all)
      Best-effort update of the selected sessions' Tightbeam-owned skill files
      to the current live identity revision, followed by an ordinary prompt
      asking each started session to re-read them. It cannot confirm that a
      session did, and it does not reload any running model context. --all
      proceeds in short steps and prints a progress line for each on stderr;
      what a step applied is kept if the run is interrupted. A busy session is
      reported and passed over. Run it again to continue or to pick those up;
      sessions that are already current are passed quickly.
  onboard --first-run [--check]
      Start the welcome on a fresh installation and print the Tour Guide's
      Tuner link. At a terminal, also open it in the browser and wait up to 30
      minutes to open the project's tab; Ctrl-C leaves the welcome marked
      complete. --check exits 0 when onboarding is pending, without changing
      anything.
  onboard openai|anthropic [--api-key] [--owner <user>]
      Run this machine's model-provider credential onboarding flow. Without
      --api-key this is the interactive subscription ceremony. With it the flow is
      non-interactive and the KEY is read from stdin -- never as an argument,
      which would put a secret in this machine's process table:
        printenv ANTHROPIC_API_KEY | tightbeam onboard anthropic --api-key
      The key is validated against the provider before it is banked, and it
      never leaves this machine.
      A process without a session uses --owner <user> for sign-in and recovery
      notifications. Session callers retain their session owner.
{{REGISTERED_PROVIDERS}}
  onboard cursor --api-key
      Cursor is API-key only; --api-key is required (no subscription login).
      The KEY is read from stdin -- never as an argument:
        printenv CURSOR_API_KEY | tightbeam onboard cursor --api-key
      The key is validated against the provider before it is banked, and it
      never leaves this machine.
  onboard opencode-go (--api-key | --daemon-credential)
      Bank an OpenCode Go API key for Pi and OpenCode. --api-key reads and validates the key
      from stdin. --daemon-credential asks the gateway daemon to read the fixed
      owner-private opencode-go-api-key file from its configured credentials
      directory; no key or staging path crosses the CLI wire. OpenCode Go has no
      subscription onboarding path here.
  onboard local-openai --name NAME --endpoint URL [--api-key]
      Bank a host-scoped local OpenAI-compatible provider. The endpoint base URL
      is required. An API key is optional and, when present, is read from stdin
      -- never as an argument. The endpoint is live-probed with GET /v1/models
      before anything is banked.
  onboard github [--hostname github.com] [--remote URL]
      Prove or create this host's GitHub CLI browser/device login, then stamp
      non-secret capability metadata. The credential is banked file-backed
      (0600) in Tightbeam's own gh config dir and agents reach it via
      GH_CONFIG_DIR, because daemon-descended agent environments cannot read
      the OS login keychain. With --remote, also prove git can read that
      repository. This never asks an agent for a PAT.
  onboard anthropic|openai|opencode-go|antigravity --account new --label LABEL
  onboard anthropic|openai|opencode-go|antigravity --account <accountId>
      Sign in one more account for a harness (Claude, Codex, Pi, Antigravity),
      or sign an existing account in again. Requires provider accounts to be
      enabled. Each account gets its own login home, and the harness's own
      sign-in runs into it: the vendor's login program for Claude, Codex and
      Antigravity. Pi reads its OpenCode Go API key from stdin:
        printenv OPENCODE_API_KEY | tightbeam onboard opencode-go --account new --label Work
      Cursor keeps one API key per machine and has no separate accounts.

  add-user <userId> [--admin]
      Add a user, optionally as an admin. An existing admin may run this over
      the ordinary gateway path. On an empty local org, the first user is
      created directly and becomes admin by the existing cold-start rule.
  accounts list | show <accountId>
      List provider accounts and see their login and serving status.
      Pass --json for the API response. With an organization credential,
      select read visibility with --as-user or --as-process.
      accounts use <accountId>
      accounts rename <accountId> <label>
      accounts enable|disable|remove|verify <accountId>
      Enable and disable change one login’s eligibility.

  user-accounts [--user <userId>]
      List the accounts a user has on other services, such as github or jira,
      and which one is the default for each. Without --user, this is the
      calling session's own user; the result names the user. Use the list to
      choose an account or to find where to reach someone. It guides agents and
      restricts nothing. Tightbeam stores each service and account as given and
      does not check them. `tightbeam accounts` is separate: it manages model
      provider logins.
  user-account-add <service> <account> [--default] [--user <userId>]
      Add an account to a user's list. Use --default to make a new or already
      listed account the user's default for that service:
        tightbeam user-account-add github octocat --default
        tightbeam user-account-add jira sam@example.com --user sam
      <account> is the name the service or its own tool uses. Never put a
      password, key, token or other secret here: anyone in the organization can
      read the list.
  user-account-remove <service> <account> [--user <userId>]
      Remove an account from a user's list.

  config get default-archetype|default-priority  read an organization default
  config set default-archetype <name>            set the default spawn archetype
  config set default-priority <0..8>              set the default card priority
  config get <holder-prod setting>
      Read any holder-prod setting below and its source (persisted, environment, or default).
  config set holder-prod-hourly-cap <positive integer>
  config set holder-prod-mode sending|report-only|off
  config set holder-prod-quiet-minutes <1..525600>
  config set holder-prod-scan-interval-seconds <positive integer>
  config set holder-prod-per-scan-cap <positive integer>
      Apply a holder prod setting immediately and persist it across restarts.
      Report-only records what would be sent. Off stops holder prods.
      Stored values override boot defaults from TIGHTBEAM_HOLDER_PROD_HOURLY_CAP,
      TIGHTBEAM_HOLDER_PROD_MODE, TIGHTBEAM_HOLDER_PROD_QUIET_MINUTES,
      TIGHTBEAM_HOLDER_PROD_SCAN_INTERVAL_SECONDS, and TIGHTBEAM_HOLDER_PROD_PER_SCAN_CAP.
      With MODE unset, legacy TIGHTBEAM_HOLDER_PROD_REPORT_ONLY=true selects
      report-only. Built-in defaults are 16 per rolling hour, mode off,
      30 quiet minutes, a scan every 60 seconds, and 16 admissions per scan.
      To enable sending without a restart, set holder-prod-mode to sending.
  holder-prod-report [--since <epochMs>] [--until <epochMs>]
      Admin read. Report delivered prods, the next recorded holder action,
      repeats, holder activity at delivery, and per-scan reader/writer timings.
      The window defaults to the last 24 hours, with a maximum of 7 days.
      The start is inclusive and the end is exclusive (Unix milliseconds).
      Progress is a progress attest or produced artifact. Recent holder progress
      means a progress attest within 30 minutes before delivery. A response must
      precede the next prod for that assignment and holder and the window end.
      Writer timing covers admission inside the transaction, before recording
      the sample and committing. Turn-finish latency measures committed
      Ledger.finish calls, including writer queueing, commit, and recognition.
      Turn samples reset when the holder prod scheduler restarts.
  config get account-switching [--harness <harness>]
      show automatic provider account switching
  config set account-switching on|off [--harness <harness>]
      configure automatic switching for the selected harness, or for both
  host-env-set --host <host> --harness <harness> NAME=VALUE
      Set one host- and harness-scoped environment overlay. The result states
      when the adapter will observe the new value.
  host-env-list [--host <host>] [--harness <harness>]
      List environment overlays, optionally filtered by exact host and harness.
  host-env-unset --host <host> --harness <harness> NAME
      Remove one exact environment overlay.
  host-env-set [--host <host>] --sentinel <sentinel> NAME=VALUE
  host-env-list [--host <host>] --sentinel <sentinel>
  host-env-unset [--host <host>] --sentinel <sentinel> NAME
      Manage a sentinel's settings on this gateway's host. They reach only that
      sentinel, never a harness; results show names, never values.
  host-toolchain-set --host <host> --dirs '<json-array>'
      Replace the host's ordered toolchain directories. An empty array restores
      the inherited PATH. The result previews the PATH shape adapters will use.
  harness-process list
      List the durable harness launch ledger, newest launch first.
  harness-process settle <launch-id> --adapter-key <key>
      Settle a launch identified by its launch ID and adapter key.

  session-diagnose --session EXACT [--as <role> | --as-user USER | --as-process <name>] [--json]
      Read a session's process metadata without querying or changing the database.

  setup [--mode quick|full] [--yes] [--dry-run]
      Set up this machine from a verified Tightbeam release. When that release is
      newer than a finished installation, upgrade it in place without questions.
      Without --mode, a finished installation keeps its mode; a new one asks.

  upgrade [--if-installed] [--dry-run]
      Upgrade an installation made by setup to the newest release from where it
      came: its Homebrew package or npm. The service restarts with a backup of the
      database; if the new version does not start, the old one comes back with its
      data. In full mode sudo may ask for a password. With --if-installed, do
      nothing and print nothing when there is no installation, nothing newer, or
      the newer release already failed to start here.

  doctor [--json] [--base-dir p] [--as <role> | --as-user <userId> | --as-process <name>]
      Check the local Tightbeam installation and report its health, with each
      learned sentinel's state and what remains to set it up. Sentinel status
      comes from the gateway under the given identity (this session's by
      default); setting values are never shown.

  deploy --host <host> --service <service> --assignment <id> --approval <dr_|art_id>
         [--release-tag <tag> --package <tgz> --sums SHA256SUMS --provenance <json> [--root <dir>]]
         [--config <artifactId>:<path> ...] [--notice-wait 5m]
  deploy --readback <attemptId> --work-item <workItemId> [--assignment <id>]
      The install-and-restart step for a production systemd host. Records who
      deployed what, where, when, under whose approval and with what result, and
      tells the work item's owner. Run `tightbeam deploy --help` for details.

  update-clients
      As an admin, check registered satellite CLI versions and copy this CLI
      to compatible satellites whose versions differ.

  assimilate <ssh-dest> [--name n] [--base-dir p] [--harness {{HARNESSES_CSV}}]
             [--dry-run]
      Prepare a machine to run agent harnesses and register it as a host
      (admin). Probes ssh, node, npm, rsync and the CLI of every harness
      being enabled, creates the base dir, installs the ACP adapters at the
      exact versions this gateway launches with and this CLI, and records
      the host. --dry-run runs that probe for real and writes nothing else.
      HARNESS CLIs ARE YOURS TO INSTALL. Tight Beam installs its own
      plumbing on a satellite — adapters, CLI, base dir — never the
      vendors' software, and --harness <h> means "enable h here", which
      presupposes h's CLI is already there. The probe sees only what a
      non-interactive ssh session sees, so a binary reachable through a
      login shell profile alone does not count. Credentials never
      transit between machines; run `tightbeam onboard` independently on
      the assimilated host.
      After: add the host to an archetype's `where`.
        tightbeam assimilate work-1.local

  skill list | skill install [--skill <name>] [--dir <skillsDir>]
      Runs locally; needs no gateway. list shows the agent skills shipped with
      this CLI and the Tightbeam version each one was written for.
      install copies this release's agent skills into the user skills
      directory of each supported agent harness configured in your home
      directory, or into --dir only. Harnesses that are not set up are
      skipped, never created. It replaces earlier copies of the same skills
      and reports the version each replaced copy was written for. Start a
      fresh agent session afterwards.

DISCOVERY: explicit TIGHTBEAM_URL + TIGHTBEAM_TOKEN wins, then the CLI walks
  up from cwd for .tightbeam-session, then uses
  <TIGHTBEAM_BASE_DIR|TIGHTBEAM_HOME|~/.tightbeam>/gateway.json.
  TIGHTBEAM_SESSION_DISCOVERY_ROOT bounds the session walk to that directory.
  harklight-capture, wake --as-process and gateway-version skip the session
  walk when TIGHTBEAM_BASE_DIR is set and use $TIGHTBEAM_BASE_DIR/gateway.json:
  a delivering program names its gateway, and a .tightbeam-session in its
  directory is someone else's.

DURATIONS (for --after and --fallback-after): <n>ms | <n>s | <n>m | <n>h
  (e.g. 30s, 5m, 2h).

  tightbeam help | --help | -h   show this text.
  tightbeam version | --version  print this CLI's version."#;

pub fn render_help(catalog: Option<&HarnessCatalog>) -> String {
    let names = catalog.map(HarnessCatalog::names).unwrap_or_default();
    let pointer = "<registered; run tightbeam doctor>";
    let pipe = if names.is_empty() {
        pointer.to_owned()
    } else {
        names.join("|")
    };
    let csv = if names.is_empty() {
        pointer.to_owned()
    } else {
        names.join(",")
    };
    let providers = catalog
        .into_iter()
        .flat_map(|catalog| &catalog.harnesses)
        .filter_map(|harness| harness.providers.as_ref())
        .flatten()
        .map(|provider| provider.id.as_str())
        .collect::<Vec<_>>();
    let provider_note = if providers.is_empty() {
        String::new()
    } else {
        format!("      Registry provider IDs: {}.\n", providers.join(", "))
    };
    let help = HELP_TEMPLATE
        .replace("{{HARKLIGHT_MEMENTOS}}", HARKLIGHT_MEMENTO_DEFINITION)
        .replace("{{HARNESSES_PIPE}}", &pipe)
        .replace("{{HARNESSES_CSV}}", &csv)
        .replace("{{REGISTERED_PROVIDERS}}\n", &provider_note)
        .replace(
            "{{EXAMPLE_HARNESS}}",
            names.first().map(String::as_str).unwrap_or(pointer),
        );
    with_described_commands(help, crate::command_contract::commands().values())
}

/// Described CLI commands the manual does not cover yet get an entry generated
/// from their description.
fn with_described_commands<'a>(
    mut help: String,
    commands: impl Iterator<Item = &'a CommandSpec>,
) -> String {
    let missing: Vec<String> = commands
        .filter(|command| command.surface == Surface::Cli)
        .filter(|command| !help.lines().any(|line| opens_entry(line, &command.verb)))
        .map(|command| {
            let usage = described_usage(command);
            let syntax = usage.strip_prefix("usage: tightbeam ").unwrap_or(&usage);
            format!("  {syntax}\n      Described in the wire command description.")
        })
        .collect();
    if !missing.is_empty() {
        help.push_str("\nDescribed commands:\n");
        help.push_str(&missing.join("\n"));
        help.push('\n');
    }
    help
}

/// Each matching syntax line and its indented explanation come from the manual.
pub fn render_command_help(catalog: Option<&HarnessCatalog>, command: &str) -> Option<String> {
    let help = render_help(catalog);
    let mut lines = help.lines().peekable();
    let mut entries = Vec::new();

    while let Some(line) = lines.next() {
        if opens_entry(line, command) {
            let mut entry = vec![line];
            while lines.peek().is_some_and(|line| line.starts_with("   ")) {
                entry.extend(lines.next());
            }
            entries.push(entry.join("\n"));
        }
    }

    (!entries.is_empty()).then(|| entries.join("\n\n"))
}

fn opens_entry(line: &str, command: &str) -> bool {
    line.strip_prefix("  ").is_some_and(|rest| {
        !rest.starts_with(' ')
            && rest
                .strip_prefix(command)
                .is_some_and(|tail| tail.is_empty() || tail.starts_with(' '))
    })
}

const BOOLEAN_FLAGS: &[&str] = &[
    "no-notices",
    "abort",
    "admin",
    "all",
    "ambient",
    "acknowledge-loss",
    "allow-unpinned",
    "after-turn",
    "replace-queued",
    "prompt-stdin",
    "api-key",
    "clear-spec-ref",
    "clear-choices",
    "clear-mementos",
    "clear-delivery-owner",
    "clear",
    "daemon-credential",
    "dry-run",
    "help",
    "history",
    "json",
    "keep-open-descendants",
    "manifest",
    "operating-manual",
    "redaction-confirmed",
    "reply",
    "resolve",
    "rm",
    "tree",
];

/// Parsed flag values that remember which names the parser read. After a command
/// is built, a flag it never read was ignored, and the CLI says so on stderr.
#[derive(Debug, Default)]
struct ReadTracked<V> {
    values: HashMap<String, V>,
    read: RefCell<HashSet<String>>,
}

type FlagValues = ReadTracked<String>;

impl<V> ReadTracked<V> {
    fn note(&self, name: &str) {
        self.read.borrow_mut().insert(name.to_owned());
    }

    fn get(&self, name: &str) -> Option<&V> {
        self.note(name);
        self.values.get(name)
    }

    fn contains_key(&self, name: &str) -> bool {
        self.note(name);
        self.values.contains_key(name)
    }

    /// Names only: checking which flags were given is not reading them.
    fn keys(&self) -> std::collections::hash_map::Keys<'_, String, V> {
        self.values.keys()
    }

    fn is_empty(&self) -> bool {
        self.values.is_empty()
    }

    fn len(&self) -> usize {
        self.values.len()
    }

    fn was_read(&self, name: &str) -> bool {
        self.read.borrow().contains(name)
    }
}

impl<V> From<HashMap<String, V>> for ReadTracked<V> {
    fn from(values: HashMap<String, V>) -> Self {
        Self {
            values,
            read: RefCell::default(),
        }
    }
}

#[derive(Debug)]
struct Flags {
    positional: Vec<String>,
    flags: FlagValues,
    duplicates: HashSet<String>,
    repeated: ReadTracked<Vec<String>>,
    missing_values: HashSet<String>,
    body_operations: Vec<BodyUpdateOperation>,
}

#[derive(Debug)]
enum BodyUpdateOperation {
    Replace(String),
    Clear,
    MissingReplacement,
}

fn split_args(args: Vec<String>) -> Flags {
    split_args_with(args, &described_flag_is_presence)
}

/// For a described command, its description decides whether a flag it describes
/// is a presence flag (a boolean, which takes no value) or takes a value, ahead of
/// the shared list. `None` leaves an undescribed flag to the shared list.
fn described_flag_is_presence(verb: &str, flag: &str) -> Option<bool> {
    described_cli_command(verb).and_then(|command| flag_is_presence_in(command, flag))
}

fn flag_is_presence_in(command: &CommandSpec, flag: &str) -> Option<bool> {
    command
        .params
        .values()
        .find(|param| !param.substrate_only && param.flag.as_deref() == Some(flag))
        .map(|param| param.param_type == ParamType::Boolean)
}

/// `presence(verb, flag)` decides, once the command word is known, whether a
/// flag takes no value; `None` defers to the shared list.
fn split_args_with(args: Vec<String>, presence: &dyn Fn(&str, &str) -> Option<bool>) -> Flags {
    if work_item_update_after_identity_prefix(&args) {
        return split_work_item_update_args(args);
    }

    let mut positional = Vec::new();
    let mut flags = HashMap::new();
    let mut duplicates = HashSet::new();
    let mut repeated: HashMap<String, Vec<String>> = HashMap::new();
    let mut missing_values = HashSet::new();
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if let Some(name) = arg.strip_prefix("--") {
            let described = positional
                .first()
                .and_then(|verb: &String| presence(verb, name));
            if described.unwrap_or_else(|| {
                BOOLEAN_FLAGS.contains(&name)
                    || (name == "refresh"
                        && positional.first().is_some_and(|verb| verb == "capacity"))
            }) {
                if flags.insert(name.to_owned(), String::new()).is_some() {
                    duplicates.insert(name.to_owned());
                }
            } else {
                let next = args.get(index + 1);
                let missing = next.is_none();
                if missing {
                    missing_values.insert(name.to_owned());
                }
                let value = next.cloned().unwrap_or_default();
                if matches!(
                    name,
                    "memento"
                        | "role"
                        | "value"
                        | "kind-prefix"
                        | "kind"
                        | "supersedes"
                        | "detail"
                        | "where"
                ) {
                    repeated
                        .entry(name.to_owned())
                        .or_default()
                        .push(value.clone());
                }
                if flags.insert(name.to_owned(), value).is_some() {
                    duplicates.insert(name.to_owned());
                }
                if next.is_some() {
                    index += 1;
                }
            }
        } else {
            positional.push(arg.clone());
        }
        index += 1;
    }
    Flags {
        positional,
        flags: flags.into(),
        duplicates,
        repeated: repeated.into(),
        missing_values,
        body_operations: Vec::new(),
    }
}

fn work_item_update_after_identity_prefix(args: &[String]) -> bool {
    let mut index = 0;
    while let Some(flag) = args.get(index).map(String::as_str) {
        if matches!(flag, "--as" | "--as-user" | "--as-process") {
            if args.get(index + 1).is_none() {
                return false;
            }
            index += 2;
        } else {
            return flag == "work-item-update";
        }
    }
    false
}

fn split_work_item_update_args(args: Vec<String>) -> Flags {
    let mut positional = Vec::new();
    let mut flags = HashMap::new();
    let mut duplicates = HashSet::new();
    let mut missing_values = HashSet::new();
    let mut body_operations = Vec::new();
    let mut index = 0;

    while index < args.len() {
        let arg = &args[index];

        if let Some(body) = arg.strip_prefix("--body=") {
            body_operations.push(BodyUpdateOperation::Replace(body.to_owned()));
            if flags.insert("body".to_owned(), body.to_owned()).is_some() {
                duplicates.insert("body".to_owned());
            }
            index += 1;
            continue;
        }

        if arg == "--body" {
            match args.get(index + 1) {
                Some(body) if !body.starts_with("--") => {
                    body_operations.push(BodyUpdateOperation::Replace(body.clone()));
                    if flags.insert("body".to_owned(), body.clone()).is_some() {
                        duplicates.insert("body".to_owned());
                    }
                    index += 2;
                }
                _ => {
                    body_operations.push(BodyUpdateOperation::MissingReplacement);
                    index += 1;
                }
            }
            continue;
        }

        if arg == "--clear-body" {
            body_operations.push(BodyUpdateOperation::Clear);
            if flags
                .insert("clear-body".to_owned(), String::new())
                .is_some()
            {
                duplicates.insert("clear-body".to_owned());
            }
            index += 1;
            continue;
        }

        if let Some(name) = arg.strip_prefix("--") {
            if BOOLEAN_FLAGS.contains(&name) {
                if flags.insert(name.to_owned(), String::new()).is_some() {
                    duplicates.insert(name.to_owned());
                }
            } else {
                let next = args.get(index + 1);
                if next.is_none() {
                    missing_values.insert(name.to_owned());
                }
                let value = next.cloned().unwrap_or_default();
                if flags.insert(name.to_owned(), value).is_some() {
                    duplicates.insert(name.to_owned());
                }
                if next.is_some() {
                    index += 1;
                }
            }
        } else {
            positional.push(arg.clone());
        }

        index += 1;
    }

    Flags {
        positional,
        flags: flags.into(),
        duplicates,
        repeated: ReadTracked::default(),
        missing_values,
        body_operations,
    }
}

fn harklight_mementos(parsed: &Flags) -> Result<Option<Vec<String>>, String> {
    if parsed.missing_values.contains("memento") {
        return Err(
            "--memento requires a value (use an explicit empty string for an empty memento)".into(),
        );
    }
    Ok(parsed.repeated.get("memento").cloned())
}

fn inline_mementos(parsed: &Flags) -> Result<Vec<(String, String)>, String> {
    parsed
        .repeated
        .get("memento")
        .into_iter()
        .flatten()
        .map(|entry| {
            let (name, value) = entry
                .split_once('=')
                .ok_or("--memento requires <name>=<value>")?;
            if name.is_empty() || value.is_empty() {
                return Err("--memento requires non-empty name and value".to_owned());
            }
            Ok((name.to_owned(), value.to_owned()))
        })
        .collect()
}

fn nonempty(flags: &FlagValues, name: &str) -> Option<String> {
    flags.get(name).filter(|value| !value.is_empty()).cloned()
}

fn harklight_item_account(flags: &FlagValues) -> Result<Option<String>, String> {
    if flags.contains_key("ambient") {
        if flags.contains_key("account") {
            return Err("use --account or --ambient, not both".to_owned());
        }
        // An empty account on the wire selects the gateway's original connection.
        return Ok(Some(String::new()));
    }

    Ok(nonempty(flags, "account"))
}

fn complete_decision_request_id(value: &str) -> bool {
    let Some(uuid) = value.strip_prefix("dr_") else {
        return false;
    };
    let bytes = uuid.as_bytes();

    bytes.len() == 36
        && [8, 13, 18, 23]
            .into_iter()
            .all(|index| bytes[index] == b'-')
        && bytes[14] == b'4'
        && matches!(bytes[19], b'8' | b'9' | b'a' | b'b')
        && bytes.iter().enumerate().all(|(index, byte)| {
            matches!(index, 8 | 13 | 18 | 23)
                || byte.is_ascii_digit()
                || matches!(byte, b'a'..=b'f')
        })
}

/// PRESENCE, for the fields where an empty value means something. `nonempty`
/// answers "is there a value here", which silently merges "not passed" with
/// "passed empty"; a model selection needs those apart, because an empty
/// `--context` is the default window and an absent one is a question the
/// caller did not answer.
fn named(flags: &FlagValues, name: &str) -> Option<Option<String>> {
    flags.get(name).map(|value| {
        if value.is_empty() {
            None
        } else {
            Some(value.clone())
        }
    })
}

fn identity(flags: &FlagValues) -> Result<Identity, String> {
    identity_from(flags, crate::dispatch::env_setting("TIGHTBEAM_AS_PROCESS"))
}

/// A call with no identity flag is attributed to the process named by
/// `TIGHTBEAM_AS_PROCESS` when the environment sets it (a supervised sentinel's
/// calls), and to this session otherwise. An explicit flag always wins.
fn identity_from(flags: &FlagValues, as_process: Option<String>) -> Result<Identity, String> {
    let identities = [
        nonempty(flags, "as").map(Identity::Role),
        nonempty(flags, "as-user").map(Identity::User),
        nonempty(flags, "as-process").map(Identity::Process),
    ]
    .into_iter()
    .flatten()
    .collect::<Vec<_>>();

    match identities.as_slice() {
        [identity] => Ok(identity.clone()),
        [] => Ok(as_process
            .filter(|value| !value.is_empty())
            .map_or(Identity::Session, Identity::Process)),
        _ => Err(
            "identity flags are mutually exclusive: pass exactly one of --as, --as-user, or --as-process"
                .to_owned(),
        ),
    }
}

fn described_cli_command(verb: &str) -> Option<&'static CommandSpec> {
    crate::command_contract::commands()
        .get(verb)
        .filter(|command| command.surface == Surface::Cli)
}

/// The usage line for a described command, built from its description.
fn described_usage(command: &CommandSpec) -> String {
    let callable = || {
        command
            .params
            .values()
            .filter(|param| !param.substrate_only)
    };
    let mut positional: Vec<&ParamSpec> = callable()
        .filter(|param| param.positional.is_some())
        .collect();
    positional.sort_by_key(|param| param.positional);
    let in_group = |wire: &str| {
        command
            .exactly_one
            .iter()
            .any(|group| group.iter().any(|w| w == wire))
    };
    let spelling = |param: &ParamSpec| match (&param.flag, param.param_type) {
        (Some(flag), ParamType::Boolean) => format!("--{flag}"),
        (Some(flag), _) => format!("--{flag} <{}>", param.wire),
        (None, _) => format!("<{}>", param.wire),
    };
    let mut words = vec![format!("usage: tightbeam {}", command.verb)];
    words.extend(positional.iter().map(|param| {
        if param.required {
            spelling(param)
        } else {
            format!("[{}]", spelling(param))
        }
    }));
    for group in &command.exactly_one {
        let choices: Vec<String> = group
            .iter()
            .map(|wire| spelling(&command.params[wire]))
            .collect();
        words.push(format!("({})", choices.join(" | ")));
    }
    for param in callable().filter(|param| param.flag.is_some() && !in_group(&param.wire)) {
        words.push(if param.required {
            spelling(param)
        } else {
            format!("[{}]", spelling(param))
        });
    }
    words.join(" ")
}

/// Parse a command from its wire description: every caller parameter by its
/// described flag or position and type. A strict description also refuses
/// flags it does not describe; otherwise an undescribed flag is ignored and the
/// CLI warns about it.
fn parse_described(command: &CommandSpec, parsed: &Flags) -> Result<Command, String> {
    let flags = &parsed.flags;
    let usage = described_usage(command);
    if command.verb == "harklight-show" {
        harklight_item_account(flags)?;
    }
    let callable: Vec<&ParamSpec> = command
        .params
        .values()
        .filter(|param| !param.substrate_only)
        .collect();
    if command.strict {
        let described: Vec<&str> = callable
            .iter()
            .filter_map(|param| param.flag.as_deref())
            .collect();
        closed_command_flags(&command.verb, flags, &described)?;
    }
    // Positions are contiguous and required ones come first (the reader enforces
    // both), so trailing optional positions may be left out.
    let positions = callable.iter().filter(|param| param.positional.is_some());
    let required_positions = positions.clone().filter(|param| param.required).count();
    let given_positions = parsed.positional.len() - 1;
    if given_positions < required_positions
        || given_positions > positions.count()
        || callable
            .iter()
            .filter_map(|param| param.flag.as_deref())
            .any(|flag| parsed.duplicates.contains(flag))
    {
        return Err(usage);
    }

    let mut params = Vec::new();
    for param in &callable {
        let (name, raw) = match (&param.flag, param.positional) {
            (_, Some(index)) => (
                format!("<{}>", param.wire),
                parsed.positional.get(index).cloned(),
            ),
            (Some(flag), None) if param.param_type == ParamType::Boolean => (
                format!("--{flag}"),
                flags.contains_key(flag).then(String::new),
            ),
            (Some(flag), None) => (format!("--{flag}"), flags.get(flag).cloned()),
            (None, None) => {
                params.push((param.wire.clone(), stdin_object(&mut std::io::stdin())?));
                continue;
            }
        };
        let Some(raw) = raw else {
            if param.required {
                return Err(format!("{name} is required\n{usage}"));
            }
            continue;
        };
        let value = match param.param_type {
            ParamType::Boolean => serde_json::Value::Bool(true),
            ParamType::String if !raw.is_empty() => serde_json::Value::String(raw),
            ParamType::String => return Err(format!("{name} requires a value")),
            ParamType::Integer => raw
                .parse::<i64>()
                .map(serde_json::Value::from)
                .map_err(|_| format!("{name} requires an integer, got {raw:?}"))?,
            ParamType::Object | ParamType::Array => {
                let value: serde_json::Value = serde_json::from_str(&raw)
                    .map_err(|error| format!("{name} requires JSON: {error}"))?;
                let expected = if param.param_type == ParamType::Object {
                    value.is_object()
                } else {
                    value.is_array()
                };
                if !expected {
                    return Err(format!(
                        "{name} requires a JSON {}",
                        if param.param_type == ParamType::Object {
                            "object"
                        } else {
                            "array"
                        }
                    ));
                }
                value
            }
        };
        params.push((param.wire.clone(), value));
    }
    for group in &command.exactly_one {
        let given = params
            .iter()
            .filter(|(wire, _)| group.contains(wire))
            .count();
        if given != 1 {
            return Err(usage);
        }
    }

    Ok(Command::Described {
        identity: identity(flags)?,
        verb: command.verb.clone(),
        params,
    })
}

/// Reject options outside a command's supported surface before dispatch.
fn closed_command_flags(verb: &str, flags: &FlagValues, allowed: &[&str]) -> Result<(), String> {
    let mut rejected = flags
        .keys()
        .filter(|flag| {
            !matches!(flag.as_str(), "as" | "as-user" | "as-process")
                && !allowed.contains(&flag.as_str())
        })
        .map(|flag| format!("--{flag}"))
        .collect::<Vec<_>>();
    rejected.sort();

    if rejected.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "usage: tightbeam {verb} does not accept {}",
            rejected.join(", ")
        ))
    }
}

pub fn parse_after(text: &str) -> Result<String, String> {
    let after = parse_duration("after", text)?;
    // Too many digits overflow to infinity, which would be sent as null ("now").
    // Other duration flags keep sending what they always have.
    if after == "null" {
        return Err(bad_duration("after", text));
    }
    Ok(after)
}

fn parse_duration(flag: &str, text: &str) -> Result<String, String> {
    let (digits, multiplier) = if let Some(value) = text.strip_suffix("ms") {
        (value, 1.0)
    } else if let Some(value) = text.strip_suffix('s') {
        (value, 1_000.0)
    } else if let Some(value) = text.strip_suffix('m') {
        (value, 60_000.0)
    } else if let Some(value) = text.strip_suffix('h') {
        (value, 3_600_000.0)
    } else {
        return Err(bad_duration(flag, text));
    };
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return Err(bad_duration(flag, text));
    }
    let value = digits
        .parse::<f64>()
        .expect("an ASCII digit sequence parses as a JavaScript number")
        * multiplier;
    Ok(js_number_json(value))
}

const TOPLINES_USAGE: &str = "usage: tightbeam execution-map [--origin user|session|all] [--owner <userId>] [--state <state>] [--quiet-over <duration>] [--spec <name> [--spec-sha <sha>]] [--session <key>] [--tree]";

const TOPLINE_USAGE: &str = "usage: tightbeam execution-map-select (--under <workItemId> | --assignments <id,...>) [the same roster filters]";
const DURABLE_TOPLINES_USAGE: &str = "usage: tightbeam toplines [--state open|closed|all]";
const DURABLE_TOPLINE_USAGE: &str = "usage: tightbeam topline <toplineId> [--history]";
const WORKSPACE_CLEANUP_USAGE: &str = "usage: tightbeam workspace-cleanup status [--session <key>] | retry --session <key> | release --session <key> --reason <text>";

/// Every roster-filter flag, in one place, so the assignment-mode refusal and the
/// filter builder cannot drift apart.
const ROSTER_FILTER_FLAGS: &[&str] = &[
    "origin",
    "owner",
    "state",
    "quiet-over",
    "spec",
    "spec-sha",
    "session",
];

fn topline_filters(flags: &FlagValues) -> Result<ToplineFilters, String> {
    // The origin enum is closed HERE: the reader treats anything but user or
    // session as "all", so an unrecognised value must never reach it silently.
    let origin = nonempty(flags, "origin");
    if let Some(value) = &origin {
        if !matches!(value.as_str(), "user" | "session" | "all") {
            return Err(format!(
                "bad --origin value: {value} (use user, session, or all)"
            ));
        }
    }
    let state = flags.get("state").cloned();
    if let Some(value) = &state {
        if !matches!(value.as_str(), "open" | "iceboxed" | "closed" | "failed") {
            return Err(format!(
                "bad --state value: {value} (use open, iceboxed, closed, or failed)"
            ));
        }
    }
    // --spec-sha narrows a --spec cohort; alone it selects nothing nameable.
    if flags.contains_key("spec-sha") && nonempty(flags, "spec").is_none() {
        return Err("--spec-sha requires --spec <name>".to_owned());
    }
    Ok(ToplineFilters {
        origin,
        owner: nonempty(flags, "owner"),
        state,
        quiet_over_ms: nonempty(flags, "quiet-over")
            .map(|value| parse_duration("quiet-over", &value))
            .transpose()?,
        spec: nonempty(flags, "spec"),
        spec_sha: nonempty(flags, "spec-sha"),
        session: nonempty(flags, "session"),
    })
}

fn topline_mutation(
    verb: &str,
    positional: &[String],
    flags: &FlagValues,
) -> Result<Command, String> {
    let allowed = match verb {
        "topline-create" => &["title", "key", "owner"][..],
        "topline-update" => &["title", "reason", "key"][..],
        "topline-close" | "topline-reopen" => &["reason", "key"][..],
        "topline-link-work" => &["reason", "key"][..],
        "topline-unlink-work" => &["reason", "key"][..],
        "topline-concern-create" => &["title", "key"][..],
        "topline-concern-link-work" => &["reason", "key"][..],
        "topline-concern-unlink-work" => &["reason", "key"][..],
        "topline-work-leave-unlinked" => &["reason", "key"][..],
        _ => return Err(format!("unknown Topline operation: {verb}")),
    };
    closed_command_flags(verb, flags, allowed)?;
    let required = |name| nonempty(flags, name).ok_or_else(|| format!("{verb} requires --{name}"));
    let exact = |count| {
        if positional.len() == count {
            Ok(())
        } else {
            Err(format!(
                "usage: tightbeam {verb} has an invalid argument count"
            ))
        }
    };
    let key = || required("key").map(|value| ("idempotencyKey".to_owned(), value));
    let reason = || required("reason").map(|value| ("reason".to_owned(), value));
    let title = || required("title").map(|value| ("title".to_owned(), value));
    let params = match verb {
        "topline-create" => {
            exact(1)?;
            let mut values = vec![title()?, key()?];
            if let Some(owner) = nonempty(flags, "owner") {
                values.push(("ownerUserId".to_owned(), owner));
            }
            values
        }
        "topline-update" => {
            exact(2)?;
            vec![
                ("toplineId".to_owned(), positional[1].clone()),
                title()?,
                reason()?,
                key()?,
            ]
        }
        "topline-close" | "topline-reopen" => {
            exact(2)?;
            vec![
                ("toplineId".to_owned(), positional[1].clone()),
                reason()?,
                key()?,
            ]
        }
        "topline-link-work" => {
            exact(3)?;
            vec![
                ("toplineId".to_owned(), positional[1].clone()),
                ("workItemId".to_owned(), positional[2].clone()),
                reason()?,
                key()?,
            ]
        }
        "topline-unlink-work" => {
            exact(2)?;
            vec![
                ("membershipId".to_owned(), positional[1].clone()),
                reason()?,
                key()?,
            ]
        }
        "topline-concern-create" => {
            exact(2)?;
            vec![
                ("toplineId".to_owned(), positional[1].clone()),
                title()?,
                key()?,
            ]
        }
        "topline-concern-link-work" => {
            exact(3)?;
            vec![
                ("concernId".to_owned(), positional[1].clone()),
                ("workItemId".to_owned(), positional[2].clone()),
                reason()?,
                key()?,
            ]
        }
        "topline-concern-unlink-work" => {
            exact(3)?;
            vec![
                ("concernId".to_owned(), positional[1].clone()),
                ("workItemId".to_owned(), positional[2].clone()),
                reason()?,
                key()?,
            ]
        }
        "topline-work-leave-unlinked" => {
            exact(2)?;
            vec![
                ("workItemId".to_owned(), positional[1].clone()),
                reason()?,
                key()?,
            ]
        }
        _ => unreachable!("closed above"),
    };
    Ok(Command::ToplineMutation {
        identity: identity(flags)?,
        verb: verb.to_owned(),
        params,
    })
}

/// `--at` keeps JavaScript number coercion for every value that yields a finite
/// number. A value that does not (`abc`, `Infinity`, `0x`) used to be sent as
/// null, which the server reads as "now", so it is refused here instead.
fn parse_at(text: &str) -> Result<String, String> {
    let value = number_coercion(text);
    if value.is_finite() {
        Ok(js_number_json(value))
    } else {
        Err(format!(
            "bad --at value: {text} (use epoch milliseconds, e.g. 1767225600000)"
        ))
    }
}

fn bad_duration(flag: &str, text: &str) -> String {
    format!("bad --{flag} value: {text} (use e.g. 30s, 5m, 2h)")
}

fn number_coercion(text: &str) -> f64 {
    let text =
        text.trim_matches(|character: char| character.is_whitespace() || character == '\u{feff}');
    if text.is_empty() {
        return 0.0;
    }

    for (prefix, radix) in [
        ("0x", 16),
        ("0X", 16),
        ("0b", 2),
        ("0B", 2),
        ("0o", 8),
        ("0O", 8),
    ] {
        if let Some(digits) = text.strip_prefix(prefix) {
            if digits.is_empty() {
                return f64::NAN;
            }
            let mut value = 0.0;
            for digit in digits.chars() {
                let Some(digit) = digit.to_digit(radix) else {
                    return f64::NAN;
                };
                value = value * f64::from(radix) + f64::from(digit);
            }
            return value;
        }
    }

    match text {
        "Infinity" | "+Infinity" => f64::INFINITY,
        "-Infinity" => f64::NEG_INFINITY,
        _ => text.parse::<f64>().unwrap_or(f64::NAN),
    }
}

fn js_number_json(value: f64) -> String {
    if !value.is_finite() {
        return "null".to_owned();
    }
    if value == 0.0 {
        return "0".to_owned();
    }

    let negative = value.is_sign_negative();
    let rendered = value.abs().to_string();
    let (mantissa, explicit_exponent) =
        rendered
            .split_once(['e', 'E'])
            .map_or((rendered.as_str(), 0), |(mantissa, exponent)| {
                (
                    mantissa,
                    exponent.parse::<i32>().expect("f64 exponent is valid"),
                )
            });
    let decimal = mantissa.find('.').unwrap_or(mantissa.len());
    let mut digits = mantissa.replace('.', "");
    let leading_zeroes = digits.bytes().take_while(|byte| *byte == b'0').count();
    digits.drain(..leading_zeroes);
    let exponent = explicit_exponent + decimal as i32 - leading_zeroes as i32 - 1;

    let body = if (-6..=20).contains(&exponent) {
        let decimal = exponent + 1;
        if decimal <= 0 {
            format!("0.{}{}", "0".repeat((-decimal) as usize), digits)
        } else if decimal as usize >= digits.len() {
            format!("{}{}", digits, "0".repeat(decimal as usize - digits.len()))
        } else {
            let decimal = decimal as usize;
            format!("{}.{}", &digits[..decimal], &digits[decimal..])
        }
    } else {
        while digits.ends_with('0') {
            digits.pop();
        }
        let fraction = if digits.len() > 1 {
            format!(".{}", &digits[1..])
        } else {
            String::new()
        };
        let sign = if exponent >= 0 { "+" } else { "" };
        format!("{}{fraction}e{sign}{exponent}", &digits[..1])
    };

    if negative { format!("-{body}") } else { body }
}

fn generated_key() -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let millis = now.as_millis();
    let mut value = (now.as_nanos() as u64) ^ u64::from(std::process::id());
    let mut suffix = [b'0'; 6];
    const DIGITS: &[u8; 36] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    for byte in suffix.iter_mut().rev() {
        *byte = DIGITS[(value % 36) as usize];
        value /= 36;
    }
    format!("cli_{millis}_{}", String::from_utf8_lossy(&suffix))
}

#[cfg(test)]
pub fn parse(args: Vec<String>) -> Result<Command, String> {
    parse_with_optional_catalog(args, None)
}

#[cfg(test)]
pub fn parse_with_catalog(args: Vec<String>, catalog: &HarnessCatalog) -> Result<Command, String> {
    parse_with_optional_catalog(args, Some(catalog))
}

#[cfg(test)]
fn parse_with_optional_catalog(
    args: Vec<String>,
    supplied_catalog: Option<&HarnessCatalog>,
) -> Result<Command, String> {
    parse_reporting_ignored(args, supplied_catalog).0
}

/// Parse a command line and also name the flags the chosen command never read.
/// Those flags change nothing; the caller may warn about them. Help and refused
/// command lines report none.
pub fn parse_with_ignored_flags(args: Vec<String>) -> (Result<Command, String>, Vec<String>) {
    parse_reporting_ignored(args, None)
}

fn parse_reporting_ignored(
    args: Vec<String>,
    supplied_catalog: Option<&HarnessCatalog>,
) -> (Result<Command, String>, Vec<String>) {
    let parsed = split_args(args);
    let result = parse_flags(&parsed, supplied_catalog, &mut std::io::stdin());
    let ignored = match &result {
        Ok(Command::Help | Command::CommandHelp(_)) | Err(_) => Vec::new(),
        Ok(_) => parsed.ignored_flags(),
    };
    (result, ignored)
}

impl Flags {
    /// The body edits `work-item-update` was given. Reading them reads the flags
    /// that spelled them.
    fn body_operations(&self) -> &[BodyUpdateOperation] {
        self.flags.note("body");
        self.flags.note("clear-body");
        &self.body_operations
    }

    fn ignored_flags(&self) -> Vec<String> {
        let mut ignored: Vec<String> = self
            .flags
            .keys()
            .filter(|name| !self.flags.was_read(name) && !self.repeated.was_read(name))
            .cloned()
            .collect();
        ignored.sort();
        ignored
    }
}

#[cfg(test)]
pub(crate) fn parse_with_input(
    argv: Vec<String>,
    catalog: &HarnessCatalog,
    input: &mut dyn std::io::Read,
) -> Result<Command, String> {
    parse_flags(&split_args(argv), Some(catalog), input)
}

fn stdin_object(input: &mut dyn std::io::Read) -> Result<serde_json::Value, String> {
    let value: serde_json::Value = serde_json::from_reader(input)
        .map_err(|_| "expected one JSON object on stdin")?;
    if value.is_object() {
        Ok(value)
    } else {
        Err("expected one JSON object on stdin".into())
    }
}

fn parse_flags(
    parsed: &Flags,
    supplied_catalog: Option<&HarnessCatalog>,
    input: &mut dyn std::io::Read,
) -> Result<Command, String> {
    let command = parsed.positional.first().map(String::as_str);
    // `-h` never becomes a flag: split_args only recognizes `--`-prefixed names, so it
    // arrives as a positional and the old `flags["h"]` test could never fire.
    let asked_for_help = parsed.flags.contains_key("help")
        || parsed.positional.iter().any(|value| value == "-h")
        || command.is_none();
    match command {
        None => return Ok(Command::Help),
        // `help <command>` and `<command> --help` are the same question.
        Some("help" | "-h") => {
            return Ok(match parsed.positional.get(1) {
                Some(topic) => Command::CommandHelp(topic.clone()),
                None => Command::Help,
            });
        }
        Some(named) if asked_for_help => return Ok(Command::CommandHelp(named.to_owned())),
        Some(_) => {}
    }

    let flags = &parsed.flags;
    if flags.contains_key("succeeds") && !matches!(command, Some("assign" | "dispatch")) {
        return Err("--succeeds is valid only with assign or dispatch".to_owned());
    }
    if matches!(flags.get("succeeds"), Some(value) if value.is_empty()) {
        return Err("--succeeds requires a non-empty assignment id".to_owned());
    }
    match command.expect("checked above") {
        "gateway-version" => {
            if parsed.positional.len() != 1 || !flags.is_empty() {
                return Err("usage: tightbeam gateway-version".to_owned());
            }
            Ok(Command::GatewayVersion)
        }
        "doctor" => {
            let base_dir = nonempty(flags, "base-dir");
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "json" | "base-dir" | "as" | "as-user" | "as-process"
                    )
                })
                || (flags.contains_key("base-dir") && base_dir.is_none())
            {
                return Err(
                    "usage: tightbeam doctor [--json] [--base-dir DIR] [--as <role> | --as-user <userId> | --as-process <name>]"
                        .to_owned(),
                );
            }
            Ok(Command::Doctor {
                identity: identity(flags)?,
                json: flags.contains_key("json"),
                base_dir,
            })
        }
        "session-diagnose" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "session" | "as" | "as-user" | "as-process" | "json"
                    )
                })
            {
                return Err(
                    "usage: tightbeam session-diagnose --session EXACT [--as <role> | --as-user USER | --as-process <name>] [--json]"
                        .to_owned(),
                );
            }
            let session_key =
                nonempty(flags, "session").ok_or("session-diagnose requires --session")?;
            if session_key.len() > 512
                || nonempty(flags, "as-user").is_some_and(|user| user.len() > 128)
            {
                return Err("diagnostic_request_limit".to_owned());
            }
            Ok(Command::SessionDiagnose {
                identity: identity(flags)?,
                session_key,
            })
        }
        "harness-process" => parse_harness_process(&parsed, flags),
        "wake" => {
            let targets = [
                nonempty(flags, "session").map(Target::Session),
                nonempty(flags, "role").map(Target::Role),
                nonempty(flags, "user").map(Target::User),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>();
            if parsed.positional.get(1).is_some() || targets.len() != 1 {
                return Err("usage: tightbeam wake exactly one of --session <key>, --role <name>, --user <id> --prompt ...".to_owned());
            }
            let prompt = if flags.contains_key("prompt-stdin") {
                if flags.contains_key("prompt") {
                    return Err("--prompt and --prompt-stdin are mutually exclusive".to_owned());
                }
                let mut prompt = String::new();
                input
                    .read_to_string(&mut prompt)
                    .map_err(|error| format!("could not read the prompt from stdin: {error}"))?;
                Some(prompt).filter(|prompt| !prompt.is_empty())
            } else {
                nonempty(flags, "prompt")
            }
            .ok_or_else(|| "--prompt is required (a wake must carry a prompt)".to_owned())?;
            for (name, error) in [
                ("at", "--at requires a time in epoch milliseconds"),
                ("after", "--after requires a duration such as 30m"),
                ("when-fact", "--when-fact requires a non-empty kind"),
                ("when-scope", "--when-scope requires a non-empty scope"),
                (
                    "fallback-after",
                    "--fallback-after requires a non-empty duration",
                ),
            ] {
                if flags.get(name).is_some_and(String::is_empty) {
                    return Err(error.to_owned());
                }
            }
            let after_ms = nonempty(flags, "after")
                .map(|value| parse_after(&value))
                .transpose()?;
            let fallback_after_ms = nonempty(flags, "fallback-after")
                .map(|value| parse_duration("fallback-after", &value))
                .transpose()?;
            let cron = nonempty(flags, "cron");
            if flags.get("cron").is_some_and(String::is_empty) {
                return Err("--cron requires a five-field schedule".to_owned());
            }
            if cron.is_some()
                && [
                    "after",
                    "at",
                    "fallback-after",
                    "when-fact",
                    "when-scope",
                    "predicate",
                    "after-turn",
                    "replace-queued",
                ]
                .iter()
                .any(|flag| flags.contains_key(*flag))
            {
                return Err("--cron cannot be combined with another trigger".to_owned());
            }
            let at = nonempty(flags, "at")
                .map(|value| parse_at(&value))
                .transpose()?;
            let condition_kind = nonempty(flags, "when-fact");
            let condition_scope = nonempty(flags, "when-scope");
            let predicate = nonempty(flags, "predicate")
                .map(|encoded| {
                    let value = serde_json::from_str::<serde_json::Value>(&encoded)
                        .map_err(|error| format!("--predicate must be a JSON object: {error}"))?;
                    if value.is_object() {
                        Ok(value)
                    } else {
                        Err("--predicate must be a JSON object".to_owned())
                    }
                })
                .transpose()?;
            let assignment_id = nonempty(flags, "assignment");
            let after_turn = flags.contains_key("after-turn");
            let replace_queued = flags.contains_key("replace-queued");
            let prod_id = nonempty(flags, "prod-id");
            let wait = predicate.is_some() || after_turn;

            if condition_scope.is_some() && condition_kind.is_none() {
                return Err("--when-scope requires --when-fact".to_owned());
            }
            if fallback_after_ms.is_some() && condition_kind.is_none() && predicate.is_none() {
                return Err("--fallback-after requires --when-fact".to_owned());
            }
            if after_ms.is_some() && fallback_after_ms.is_some() {
                return Err("--after and --fallback-after are mutually exclusive".to_owned());
            }
            if condition_kind.is_some() && after_ms.is_some() {
                return Err("--after cannot be used with --when-fact".to_owned());
            }
            if condition_kind.is_some() && fallback_after_ms.is_none() && at.is_none() {
                return Err(
                    "a condition wake requires a fallback (--fallback-after / --at)".to_owned(),
                );
            }
            if fallback_after_ms.is_some() && at.is_some() {
                return Err("--fallback-after and --at are mutually exclusive".to_owned());
            }
            if predicate.is_some() && after_turn {
                return Err("--predicate and --after-turn are mutually exclusive".to_owned());
            }
            if wait && assignment_id.is_none() {
                return Err("--predicate and --after-turn require --assignment".to_owned());
            }
            if replace_queued && assignment_id.is_none() {
                return Err("--replace-queued requires --assignment".to_owned());
            }
            if replace_queued && wait {
                return Err(
                    "--replace-queued cannot be combined with --predicate or --after-turn"
                        .to_owned(),
                );
            }
            if flags.get("prod-id").is_some_and(|id| id.trim().is_empty()) {
                return Err("--prod-id requires a non-empty id".to_owned());
            }
            if prod_id.is_some()
                && (wait || condition_kind.is_some() || cron.is_some() || replace_queued)
            {
                return Err("--prod-id requires an ordinary prompt wake".to_owned());
            }
            if predicate.is_some() && fallback_after_ms.is_none() && at.is_none() {
                return Err(
                    "a predicate wake requires a fallback (--fallback-after / --at)".to_owned(),
                );
            }
            if after_turn && (after_ms.is_some() || fallback_after_ms.is_some() || at.is_some()) {
                return Err("--after-turn uses registration time and cannot be combined with --after, --fallback-after, or --at".to_owned());
            }
            if wait && condition_kind.is_some() {
                return Err(
                    "--predicate/--after-turn cannot be combined with --when-fact".to_owned(),
                );
            }
            let plain_immediate = after_ms.is_none()
                && at.is_none()
                && cron.is_none()
                && assignment_id.is_none();
            let idempotency_key = if condition_kind.is_some() || wait || plain_immediate {
                nonempty(flags, "key")
            } else {
                None
            };
            if flags.get("class").is_some_and(String::is_empty) {
                return Err("--class requires a class name".to_owned());
            }
            Ok(Command::Wake {
                identity: identity(flags)?,
                target: targets.into_iter().next().expect("exactly one target"),
                prompt,
                after_ms: fallback_after_ms.or(after_ms),
                at,
                cron,
                condition_kind,
                condition_scope,
                predicate,
                assignment_id,
                after_turn,
                wait_reason: flags.get("wait-reason").cloned(),
                replace_queued,
                prod_id,
                idempotency_key,
                class: nonempty(flags, "class"),
            })
        }
        "condition" => {
            if parsed.positional.len() != 1 {
                return Err(
                    "usage: tightbeam condition --kind <kind> [--scope <scope>] [--key <idempotencyKey>] [--payload '<JSON object>']"
                        .to_owned(),
                );
            }
            Ok(Command::Condition {
                identity: identity(flags)?,
                kind: nonempty(flags, "kind").ok_or_else(|| {
                    "--kind is required (a condition fact requires a kind)".to_owned()
                })?,
                scope: nonempty(flags, "scope"),
                idempotency_key: nonempty(flags, "key"),
                payload: nonempty(flags, "payload"),
            })
        }
        "fact-get" => {
            closed_command_flags("fact-get", flags, &["kind", "scope"])?;
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam fact-get --kind <kind> [--scope <scope>]".to_owned());
            }
            Ok(Command::FactGet {
                identity: identity(flags)?,
                kind: nonempty(flags, "kind").ok_or("--kind is required")?,
                scope: nonempty(flags, "scope"),
            })
        }
        "fact-demand" => {
            closed_command_flags("fact-demand", flags, &["kind-prefix"])?;
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam fact-demand [--kind-prefix <prefix>]...".to_owned());
            }
            let prefixes = parsed
                .repeated
                .get("kind-prefix")
                .cloned()
                .unwrap_or_default();
            if prefixes.iter().any(String::is_empty) {
                return Err("--kind-prefix requires a nonempty prefix".to_owned());
            }
            Ok(Command::FactDemand {
                identity: identity(flags)?,
                prefixes,
            })
        }
        "fact-producer-claim" => {
            closed_command_flags(
                "fact-producer-claim",
                flags,
                &["producer", "kind", "live-for"],
            )?;
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam fact-producer-claim --producer <name> --kind <kind> [--kind <kind>]... --live-for <duration>".to_owned());
            }
            let producer = nonempty(flags, "producer").ok_or("--producer is required")?;
            let kinds = parsed.repeated.get("kind").cloned().unwrap_or_default();
            if kinds.is_empty() || kinds.iter().any(|kind| kind.trim().is_empty()) {
                return Err("--kind requires one or more nonblank kinds".to_owned());
            }
            let live_for_ms = parse_duration(
                "live-for",
                &nonempty(flags, "live-for").ok_or("--live-for is required")?,
            )?;
            Ok(Command::FactProducerClaim {
                identity: identity(flags)?,
                producer,
                kinds,
                live_for_ms,
            })
        }
        "fact-producers" => {
            closed_command_flags("fact-producers", flags, &[])?;
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam fact-producers".to_owned());
            }
            Ok(Command::FactProducers {
                identity: identity(flags)?,
            })
        }
        "harness-health-observe-other" => {
            let allowed = [
                "as",
                "as-user",
                "as-process",
                "harness",
                "host",
                "source-session",
                "description",
                "evidence-mode",
                "observed-state",
                "exact-error",
                "exact-probe",
                "output-digest",
                "recovery-condition",
                "not-known-class",
                "observed-at",
                "valid-until",
                "world-status",
                "redaction-confirmed",
                "key",
                "correlation-id",
            ];
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| !allowed.contains(&flag.as_str()))
            {
                return Err("usage: tightbeam harness-health-observe-other --harness <harness> --host <host> --source-session <session> --description <text> --evidence-mode exact_error|probe_digest [--exact-error <text> | --output-digest <sha256>] --observed-state <text> --exact-probe <text> --recovery-condition <text> --not-known-class <text> [--observed-at <ms>] --valid-until <ms> --world-status PROVEN|UNKNOWN --redaction-confirmed --key <idempotencyKey> (UNKNOWN requires exact_error evidence)".to_owned());
            }
            let evidence_mode = nonempty(flags, "evidence-mode")
                .ok_or_else(|| "--evidence-mode is required".to_owned())?;
            if !matches!(evidence_mode.as_str(), "exact_error" | "probe_digest") {
                return Err("--evidence-mode must be exact_error or probe_digest".to_owned());
            }
            let world_status = nonempty(flags, "world-status")
                .ok_or_else(|| "--world-status is required".to_owned())?;
            if !matches!(world_status.as_str(), "PROVEN" | "UNKNOWN") {
                return Err("--world-status must be PROVEN or UNKNOWN".to_owned());
            }
            let exact_error = nonempty(flags, "exact-error");
            let output_digest = nonempty(flags, "output-digest");
            if evidence_mode == "exact_error" && exact_error.is_none() {
                return Err("--exact-error is required for exact_error evidence".to_owned());
            }
            if evidence_mode == "probe_digest" && output_digest.is_none() {
                return Err("--output-digest is required for probe_digest evidence".to_owned());
            }
            let observed_at = nonempty(flags, "observed-at");
            let valid_until = nonempty(flags, "valid-until")
                .ok_or_else(|| "--valid-until is required".to_owned())?;
            Ok(Command::HarnessHealthObserveOther {
                identity: identity(flags)?,
                harness: nonempty(flags, "harness")
                    .ok_or_else(|| "--harness is required".to_owned())?,
                host: nonempty(flags, "host").ok_or_else(|| "--host is required".to_owned())?,
                source_session: nonempty(flags, "source-session")
                    .ok_or_else(|| "--source-session is required".to_owned())?,
                description: nonempty(flags, "description")
                    .ok_or_else(|| "--description is required".to_owned())?,
                evidence_mode,
                observed_state: nonempty(flags, "observed-state")
                    .ok_or_else(|| "--observed-state is required".to_owned())?,
                exact_error,
                exact_probe: nonempty(flags, "exact-probe")
                    .ok_or_else(|| "--exact-probe is required".to_owned())?,
                output_digest,
                recovery_condition: nonempty(flags, "recovery-condition")
                    .ok_or_else(|| "--recovery-condition is required".to_owned())?,
                not_known_class: nonempty(flags, "not-known-class")
                    .ok_or_else(|| "--not-known-class is required".to_owned())?,
                observed_at: observed_at.map(|value| js_number_json(number_coercion(&value))),
                valid_until: js_number_json(number_coercion(&valid_until)),
                world_status,
                redaction_confirmed: flags.contains_key("redaction-confirmed"),
                idempotency_key: nonempty(flags, "key")
                    .ok_or_else(|| "--key is required".to_owned())?,
                correlation_id: nonempty(flags, "correlation-id"),
            })
        }
        "harness-health-resolve-other" => {
            let allowed = [
                "as",
                "as-user",
                "as-process",
                "harness",
                "host",
                "incident",
                "observed-state",
                "exact-probe",
                "output-digest",
                "recovery-condition-digest",
                "cause",
                "observed-at",
                "accepted-at",
                "key",
                "session",
                "correlation-id",
            ];
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| !allowed.contains(&flag.as_str()))
            {
                return Err("usage: tightbeam harness-health-resolve-other --harness <harness> --host <host> --incident <id> --observed-state <text> --exact-probe <text> --output-digest <sha256> --recovery-condition-digest <sha256> --cause <text> --key <idempotencyKey>".to_owned());
            }
            Ok(Command::HarnessHealthResolveOther {
                identity: identity(flags)?,
                harness: nonempty(flags, "harness")
                    .ok_or_else(|| "--harness is required".to_owned())?,
                host: nonempty(flags, "host").ok_or_else(|| "--host is required".to_owned())?,
                incident_id: nonempty(flags, "incident"),
                observed_state: nonempty(flags, "observed-state")
                    .ok_or_else(|| "--observed-state is required".to_owned())?,
                exact_probe: nonempty(flags, "exact-probe")
                    .ok_or_else(|| "--exact-probe is required".to_owned())?,
                output_digest: nonempty(flags, "output-digest")
                    .ok_or_else(|| "--output-digest is required".to_owned())?,
                recovery_condition_digest: nonempty(flags, "recovery-condition-digest")
                    .ok_or_else(|| "--recovery-condition-digest is required".to_owned())?,
                cause: nonempty(flags, "cause").ok_or_else(|| "--cause is required".to_owned())?,
                observed_at: nonempty(flags, "observed-at")
                    .map(|value| js_number_json(number_coercion(&value))),
                accepted_at: nonempty(flags, "accepted-at")
                    .map(|value| js_number_json(number_coercion(&value))),
                idempotency_key: nonempty(flags, "key")
                    .ok_or_else(|| "--key is required".to_owned())?,
                session_key: nonempty(flags, "session"),
                correlation_id: nonempty(flags, "correlation-id"),
            })
        }
        "harness-health-review-other" => {
            let allowed = [
                "as",
                "as-user",
                "as-process",
                "outcome",
                "named-class",
                "cause",
                "key",
            ];
            if parsed.positional.len() != 2
                || flags.keys().any(|flag| !allowed.contains(&flag.as_str()))
            {
                return Err("usage: tightbeam harness-health-review-other <incidentId> --outcome confirmed_other|reclassified|promotion_required [--named-class <class>] --cause <text> --key <idempotencyKey>".to_owned());
            }
            let outcome =
                nonempty(flags, "outcome").ok_or_else(|| "--outcome is required".to_owned())?;
            if !matches!(
                outcome.as_str(),
                "confirmed_other" | "reclassified" | "promotion_required"
            ) {
                return Err("--outcome is invalid".to_owned());
            }
            Ok(Command::HarnessHealthReviewOther {
                identity: identity(flags)?,
                incident_id: parsed.positional[1].clone(),
                outcome,
                named_class: nonempty(flags, "named-class"),
                cause: flags
                    .get("cause")
                    .filter(|value| !value.trim().is_empty())
                    .cloned()
                    .ok_or_else(|| "--cause is required and must be nonblank".to_owned())?,
                idempotency_key: nonempty(flags, "key")
                    .ok_or_else(|| "--key is required".to_owned())?,
            })
        }
        "harness-health-close-promotion" => {
            let allowed = [
                "as",
                "as-user",
                "as-process",
                "named-class",
                "spec-artifact",
                "spec-ref",
                "spec-sha256",
                "review-artifact",
                "review-attest",
                "review-assignment",
                "candidate-commit",
                "key",
            ];

            if parsed.positional.len() != 2
                || flags.keys().any(|flag| !allowed.contains(&flag.as_str()))
            {
                return Err("usage: tightbeam harness-health-close-promotion <promotionId> --named-class <class> --spec-artifact <artifactId> --review-artifact <artifactId> --review-attest <attestId> --review-assignment <assignmentId> --candidate-commit <commit> --key <idempotencyKey>".to_owned());
            }

            Ok(Command::HarnessHealthClosePromotion {
                identity: identity(flags)?,
                promotion_id: parsed.positional[1].clone(),
                named_class: nonempty(flags, "named-class")
                    .ok_or_else(|| "--named-class is required".to_owned())?,
                spec_artifact_id: nonempty(flags, "spec-artifact")
                    .ok_or_else(|| "--spec-artifact is required".to_owned())?,
                spec_ref: nonempty(flags, "spec-ref"),
                spec_sha256: nonempty(flags, "spec-sha256"),
                review_artifact_id: nonempty(flags, "review-artifact")
                    .ok_or_else(|| "--review-artifact is required".to_owned())?,
                review_attest_id: nonempty(flags, "review-attest")
                    .ok_or_else(|| "--review-attest is required".to_owned())?,
                review_assignment_id: nonempty(flags, "review-assignment")
                    .ok_or_else(|| "--review-assignment is required".to_owned())?,
                candidate_commit: nonempty(flags, "candidate-commit")
                    .ok_or_else(|| "--candidate-commit is required".to_owned())?,
                idempotency_key: nonempty(flags, "key")
                    .ok_or_else(|| "--key is required".to_owned())?,
            })
        }
        "harness-health-evidence-other" => {
            let allowed = ["as", "as-user", "as-process"];
            if parsed.positional.len() != 2
                || flags.keys().any(|flag| !allowed.contains(&flag.as_str()))
            {
                return Err(
                    "usage: tightbeam harness-health-evidence-other <incidentId>".to_owned(),
                );
            }

            Ok(Command::HarnessHealthEvidenceOther {
                identity: identity(flags)?,
                incident_id: parsed.positional[1].clone(),
            })
        }
        "harness-health-retry" => {
            let allowed = ["as", "as-user", "as-process"];
            if parsed.positional.len() != 2
                || flags.keys().any(|flag| !allowed.contains(&flag.as_str()))
            {
                return Err("usage: tightbeam harness-health-retry <incidentId>".to_owned());
            }
            Ok(Command::HarnessHealthRetry {
                identity: identity(flags)?,
                incident_id: parsed.positional[1].clone(),
            })
        }
        "artifact-content-tombstone" => {
            if parsed.positional.len() != 2
                || parsed.positional[1].is_empty()
                || nonempty(flags, "reason").is_none()
                || flags.keys().any(|flag| {
                    !matches!(flag.as_str(), "reason" | "as" | "as-user" | "as-process")
                })
            {
                return Err(
                    "usage: tightbeam artifact-content-tombstone <sha256> --reason <text>"
                        .to_owned(),
                );
            }
            Ok(Command::ArtifactContentTombstone {
                identity: identity(flags)?,
                sha256: parsed.positional[1].clone(),
                reason: nonempty(flags, "reason").unwrap(),
            })
        }
        "artifact-content-fetch" => {
            if parsed.positional.len() != 2
                || parsed.positional[1].is_empty()
                || flags
                    .keys()
                    .any(|flag| !matches!(flag.as_str(), "as" | "as-user" | "as-process"))
            {
                return Err("usage: tightbeam artifact-content-fetch <artifactId>".to_owned());
            }
            Ok(Command::ArtifactContentFetch {
                identity: identity(flags)?,
                artifact_id: parsed.positional[1].clone(),
            })
        }
        "workspace-cleanup" => {
            let action = parsed.positional.get(1).map(String::as_str).unwrap_or("");
            let session_key = nonempty(flags, "session");
            let reason = nonempty(flags, "reason");
            if parsed.positional.len() != 2
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "session" | "reason" | "as" | "as-user" | "as-process"
                    )
                })
                || !matches!(action, "status" | "retry" | "release")
                || (action != "status" && session_key.is_none())
                || (flags.contains_key("session") && session_key.is_none())
                || ((action == "release") != reason.is_some())
                || (flags.contains_key("reason") && reason.is_none())
            {
                return Err(WORKSPACE_CLEANUP_USAGE.to_owned());
            }
            Ok(Command::WorkspaceCleanup {
                identity: identity(flags)?,
                action: action.to_owned(),
                session_key,
                reason,
            })
        }
        "artifact-record" => {
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam artifact-record --kind spec|report|doc|data|other --title <title> --path <originPath> [--description <text>] [--work-item <workItemId>] [--sha256 <hex>] [--content-base64 <bytes>] [--produced-by-assignment <assignmentId>] [--allow-unpinned]".to_owned());
            }
            Ok(Command::ArtifactRecord {
                identity: identity(flags)?,
                kind: nonempty(flags, "kind").ok_or_else(|| "--kind is required".to_owned())?,
                title: nonempty(flags, "title").ok_or_else(|| "--title is required".to_owned())?,
                origin_path: nonempty(flags, "path")
                    .ok_or_else(|| "--path is required".to_owned())?,
                description: nonempty(flags, "description"),
                work_item_id: nonempty(flags, "work-item"),
                content_sha256: nonempty(flags, "sha256"),
                content_base64: flags.get("content-base64").cloned(),
                produced_by_assignment_id: nonempty(flags, "produced-by-assignment"),
                allow_unpinned: flags.contains_key("allow-unpinned"),
            })
        }
        "artifact-content-promote" => {
            if parsed.positional.len() != 2 || parsed.positional[1].is_empty() {
                return Err("usage: tightbeam artifact-content-promote <artifactId>".to_owned());
            }
            Ok(Command::ArtifactContentPromote {
                identity: identity(flags)?,
                artifact_id: parsed.positional[1].clone(),
            })
        }
        "artifact-content-capacity" => {
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam artifact-content-capacity".to_owned());
            }
            Ok(Command::ArtifactContentCapacity {
                identity: identity(flags)?,
            })
        }
        "tool-call-observed" => {
            if parsed.positional.len() != 1 || !flags.is_empty() {
                return Err("usage: tightbeam tool-call-observed".to_owned());
            }
            Ok(Command::ToolCallObserved)
        }
        "github-auth-check" => {
            if parsed.positional.len() != 1 || flags.keys().any(|flag| flag != "text-template") {
                return Err(
                    "usage: tightbeam github-auth-check [--text-template <text>]".to_owned(),
                );
            }
            Ok(Command::GithubAuthCheck {
                text_template: nonempty(flags, "text-template"),
            })
        }
        "artifacts" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "work-item" | "session" | "as" | "as-user" | "as-process"
                    )
                })
            {
                return Err(
                    "usage: tightbeam artifacts [--work-item <workItemId>] [--session <key>]"
                        .to_owned(),
                );
            }
            Ok(Command::Artifacts {
                identity: identity(flags)?,
                work_item_id: nonempty(flags, "work-item"),
                session_key: nonempty(flags, "session"),
            })
        }
        verb @ ("people-send" | "people-update" | "people-reply" | "people-withdraw"
        | "people-status" | "people-collect" | "people-report" | "people-event"
        | "people-lookup" | "people-wait") => {
            let params = match parsed.positional.as_slice() {
                [_, encoded]
                    if flags.len() == 1
                        && flags.contains_key("json")
                        && parsed.duplicates.is_empty() =>
                {
                    serde_json::from_str::<serde_json::Value>(encoded)
                        .map_err(|error| format!("invalid JSON: {error}"))?
                }
                _ => return Err(format!("{verb} requires --json '<object>'")),
            };
            if !params.is_object() {
                return Err(format!("{verb} requires a JSON object"));
            }
            Ok(Command::PeopleMessage {
                verb: verb.to_owned(),
                params,
            })
        }
        "harklight-capture" => {
            if parsed.positional.len() != 1 || flags.len() != 1 || !parsed.duplicates.is_empty() {
                return Err("usage: tightbeam harklight-capture --session <sessionKey>".into());
            }
            let session = nonempty(flags, "session").ok_or("--session is required")?;
            let envelope = stdin_object(input)?;
            Ok(Command::HarklightCapture { session, envelope })
        }
        "harklight-send" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user"
                            | "as-process"
                            | "session"
                            | "sender-id"
                            | "display-name"
                            | "title"
                            | "type"
                            | "kind"
                            | "importance"
                            | "ask"
                            | "stake"
                            | "by-when"
                            | "thread"
                            | "reply"
                            | "body"
                            | "decision-request-id"
                            | "filing-wake-id"
                            | "choices-json"
                            | "choice-groups-json"
                            | "files-json"
                            | "answer-ui"
                            | "vendor-session-id"
                            | "supersedes"
                            | "memento"
                            | "progress"
                            | "progress-stage"
                            | "progress-note"
                            | "progress-plan-json"
                            | "blocked"
                            | "next-update-due"
                            | "account"
                    )
                })
            {
                return Err("usage: tightbeam harklight-send --session new|<handle> --sender-id <id> --title <text> [--account <name>] [--type fyi|request|progress] [--kind blocker|success] [--importance low|normal|high|now] [--ask <text>] [--stake <text>] [--by-when <RFC3339>] [--thread <value>] [--display-name <text>] [--reply] [--supersedes <id>]... [--memento <value>]... [--body <text>] [--choices-json <array>] [--choice-groups-json <array>] [--files-json <array>] [--answer-ui <path>] [--vendor-session-id <id>] [--decision-request-id <dr_id>] [--filing-wake-id <wake_id>] [--progress <0..100> --progress-stage <label> [--progress-note <text>]] [--progress-plan-json <object>] [--blocked <reason>] [--next-update-due <when>]".to_owned());
            }
            let progress = flags
                .get("progress")
                .map(|value| {
                    value
                        .parse::<u32>()
                        .ok()
                        .filter(|n| *n <= 100)
                        .ok_or("--progress must be an integer from 0 to 100")
                })
                .transpose()?;
            let progress_stage = flags.get("progress-stage").cloned();
            let progress_note = flags.get("progress-note").cloned();
            if progress.is_some() {
                if progress_stage
                    .as_deref()
                    .is_none_or(|s| s.trim().is_empty())
                {
                    return Err("--progress-stage requires a nonblank label".to_owned());
                }
            } else if progress_stage.is_some() || progress_note.is_some() {
                return Err("--progress-stage and --progress-note require --progress".to_owned());
            }
            let answer_ui = flags.get("answer-ui").cloned();
            if flags.contains_key("answer-ui") && answer_ui.as_deref().is_none_or(str::is_empty) {
                return Err(
                    "--answer-ui requires a non-empty path; provide a path or remove --answer-ui"
                        .to_owned(),
                );
            }
            let message_type = match nonempty(flags, "type") {
                Some(value) if value == "progress" && progress.is_none() => {
                    return Err(
                        "--type progress requires --progress and --progress-stage".to_owned()
                    );
                }
                Some(value) => value,
                None if progress.is_some() => "progress".to_owned(),
                None if answer_ui.is_some() => {
                    return Err("--answer-ui requires --type request; add --type request or remove --answer-ui".to_owned());
                }
                None => {
                    return Err("--type is required: use --type fyi for a message the person can acknowledge or --type request for choices or a reply".to_owned());
                }
            };
            if progress.is_none() && answer_ui.is_some() && message_type != "request" {
                return Err(
                    "--answer-ui requires --type request; add --type request or remove --answer-ui"
                        .to_owned(),
                );
            }
            if answer_ui.is_some()
                && (flags.contains_key("choices-json") || flags.contains_key("reply"))
            {
                let mut conflicts = Vec::new();
                if flags.contains_key("choices-json") {
                    conflicts.push("--choices-json");
                }
                if flags.contains_key("reply") {
                    conflicts.push("--reply");
                }
                return Err(format!(
                    "--answer-ui carries its own inputs: remove {}, or drop --answer-ui and use --choices-json/--reply",
                    conflicts.join(" and ")
                ));
            }
            let decision_request_id = nonempty(flags, "decision-request-id");
            if parsed.duplicates.contains("decision-request-id")
                || decision_request_id
                    .as_deref()
                    .is_some_and(|id| !complete_decision_request_id(id))
            {
                return Err(
                    "--decision-request-id must be a complete decision request id".to_owned(),
                );
            }
            let filing_wake_id = nonempty(flags, "filing-wake-id");
            if parsed.duplicates.contains("filing-wake-id")
                || (flags.contains_key("filing-wake-id")
                    && (decision_request_id.is_none() || filing_wake_id.is_none()))
            {
                return Err("--filing-wake-id requires a wake ID and --decision-request-id".into());
            }
            let list = |name: &str| -> Result<Vec<String>, String> {
                match flags.get(name) {
                    None => Ok(Vec::new()),
                    Some(value) => serde_json::from_str::<Vec<String>>(value)
                        .map_err(|_| format!("--{name} must be a JSON array of strings")),
                }
            };
            if parsed.missing_values.contains("ask") {
                return Err("--ask requires a value".to_owned());
            }
            if parsed.missing_values.contains("thread") {
                return Err("--thread requires a value".to_owned());
            }
            if parsed.missing_values.contains("display-name") {
                return Err("--display-name requires a value".to_owned());
            }
            let sender_identity = identity(flags)?;
            Ok(Command::HarklightSend {
                identity: sender_identity,
                session: nonempty(flags, "session").ok_or("--session is required")?,
                sender_id: nonempty(flags, "sender-id").ok_or("--sender-id is required")?,
                display_name: flags.get("display-name").cloned(),
                title: nonempty(flags, "title").ok_or("--title is required")?,
                message_type,
                message_kind: flags.get("kind").cloned(),
                importance: flags.get("importance").cloned(),
                ask: flags.get("ask").cloned(),
                stake: flags.get("stake").cloned(),
                by_when: flags.get("by-when").cloned(),
                thread: flags.get("thread").cloned(),
                reply: flags.contains_key("reply"),
                body: flags.get("body").cloned(),
                choices: list("choices-json")?,
                choice_groups: match flags.get("choice-groups-json") {
                    None => None,
                    Some(value) => match serde_json::from_str::<serde_json::Value>(value) {
                        Ok(groups @ serde_json::Value::Array(_)) => Some(groups),
                        _ => {
                            return Err(
                                "--choice-groups-json must be a JSON array of groups".to_owned()
                            );
                        }
                    },
                },
                files: list("files-json")?,
                answer_ui,
                vendor_session_id: nonempty(flags, "vendor-session-id"),
                supersedes: parsed
                    .repeated
                    .get("supersedes")
                    .cloned()
                    .unwrap_or_default(),
                decision_request_id,
                filing_wake_id,
                progress,
                progress_stage,
                progress_note,
                progress_plan_json: flags.get("progress-plan-json").cloned(),
                blocked: flags.get("blocked").cloned(),
                next_update_due: flags.get("next-update-due").cloned(),
                account: nonempty(flags, "account"),
                mementos: harklight_mementos(parsed)?,
            })
        }
        "harklight-progress" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user"
                            | "as-process"
                            | "account"
                            | "ambient"
                            | "message"
                            | "memento"
                            | "clear-mementos"
                            | "percent"
                            | "stage"
                            | "note"
                            | "progress-plan-json"
                            | "blocked"
                            | "next-update-due"
                    )
                })
            {
                return Err("invalid Harklight Progress command flags".to_owned());
            }
            let mementos = harklight_mementos(parsed)?;
            let metadata_only = (mementos.is_some() || flags.contains_key("clear-mementos"))
                && ![
                    "percent",
                    "stage",
                    "note",
                    "progress-plan-json",
                    "blocked",
                    "next-update-due",
                ]
                .iter()
                .any(|key| flags.contains_key(*key));
            let plan_only = flags.contains_key("progress-plan-json")
                && !["percent", "stage", "note"]
                    .iter()
                    .any(|key| flags.contains_key(*key));
            let (percent, stage) = if plan_only || metadata_only {
                (None, None)
            } else {
                let percent = flags
                    .get("percent")
                    .and_then(|s| s.parse::<u32>().ok())
                    .filter(|n| *n <= 100)
                    .ok_or("--percent must be an integer from 0 to 100")?;
                let stage = flags
                    .get("stage")
                    .filter(|s| !s.trim().is_empty())
                    .cloned()
                    .ok_or("--stage requires a nonblank label")?;
                (Some(percent), Some(stage))
            };
            Ok(Command::HarklightProgress {
                identity: identity(flags)?,
                message: nonempty(flags, "message").ok_or("--message is required")?,
                percent,
                stage,
                note: flags.get("note").cloned(),
                progress_plan_json: flags.get("progress-plan-json").cloned(),
                blocked: flags.get("blocked").cloned(),
                next_update_due: flags.get("next-update-due").cloned(),
                account: harklight_item_account(flags)?,
                mementos,
                clear_mementos: flags.contains_key("clear-mementos"),
            })
        }
        "harklight-revise" | "harklight-retract" | "harklight-settle" => {
            let command = command.expect("checked above");
            let revise = command == "harklight-revise";
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user" | "as-process" | "message" | "account" | "ambient"
                    ) && !(command != "harklight-settle"
                        && matches!(flag.as_str(), "session" | "in-reply-to"))
                        && !(command == "harklight-settle" && flag == "op-id")
                        && !(revise
                            && matches!(
                                flag.as_str(),
                                "memento"
                                    | "clear-mementos"
                                    | "base-revision"
                                    | "title"
                                    | "body"
                                    | "choices-json"
                                    | "clear-choices"
                            ))
                })
            {
                return Err("invalid Harklight command flags".to_owned());
            }
            let identity = identity(flags)?;
            let message = nonempty(flags, "message");
            let in_reply_to = nonempty(flags, "in-reply-to");
            if flags.contains_key("in-reply-to") && in_reply_to.is_none() {
                return Err("--in-reply-to needs an entry ID".to_owned());
            }
            match command {
                "harklight-retract" => Ok(Command::HarklightRetract {
                    identity,
                    message: message.ok_or("--message is required")?,
                    session: nonempty(flags, "session"),
                    in_reply_to,
                    account: harklight_item_account(flags)?,
                }),
                "harklight-settle" => {
                    let op_id = nonempty(flags, "op-id");
                    if message.is_none() && op_id.is_none() {
                        return Err("--message or --op-id is required".to_owned());
                    }
                    Ok(Command::HarklightSettle {
                        identity,
                        message,
                        op_id,
                        account: harklight_item_account(flags)?,
                    })
                }
                _ => {
                    let message = message.ok_or("--message is required")?;
                    let base_revision = nonempty(flags, "base-revision")
                        .ok_or("--base-revision is required")?
                        .parse::<i64>()
                        .map_err(|_| "--base-revision must be a positive integer")?;
                    let choices = flags
                        .get("choices-json")
                        .map(|v| serde_json::from_str::<Vec<String>>(v))
                        .transpose()
                        .map_err(|_| "--choices-json must be a JSON array of strings")?
                        .unwrap_or_default();
                    let clear_choices = flags.contains_key("clear-choices");
                    if clear_choices && !choices.is_empty() {
                        return Err("use choices or --clear-choices, not both".to_owned());
                    }
                    let mementos = harklight_mementos(parsed)?;
                    let metadata_only = (mementos.is_some()
                        || flags.contains_key("clear-mementos"))
                        && !["title", "body", "choices-json", "clear-choices"]
                            .iter()
                            .any(|key| flags.contains_key(*key));
                    let title = if metadata_only {
                        None
                    } else {
                        Some(nonempty(flags, "title").ok_or("--title is required")?)
                    };
                    Ok(Command::HarklightRevise {
                        identity,
                        message,
                        base_revision,
                        title,
                        body: flags.get("body").cloned(),
                        choices,
                        clear_choices,
                        session: nonempty(flags, "session"),
                        in_reply_to,
                        account: harklight_item_account(flags)?,
                        mementos,
                        clear_mementos: flags.contains_key("clear-mementos"),
                    })
                }
            }
        }
        "harklight-listener-restore" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(flag.as_str(), "as" | "as-user" | "as-process" | "handle")
                })
            {
                return Err("invalid Harklight command flags".to_owned());
            }
            Ok(Command::HarklightListenerRestore {
                identity: identity(flags)?,
                handle: nonempty(flags, "handle").ok_or("--handle is required")?,
            })
        }
        "harklight-read" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(flag.as_str(), "as" | "as-user" | "as-process" | "handle")
                })
            {
                return Err("usage: tightbeam harklight-read --handle <handle>".to_owned());
            }

            Ok(Command::HarklightRead {
                identity: identity(flags)?,
                handle: nonempty(flags, "handle").ok_or("--handle is required")?,
            })
        }
        "harklight-ack" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user" | "as-process" | "handle" | "event"
                    )
                })
            {
                return Err(
                    "usage: tightbeam harklight-ack --handle <handle> --event <id>".to_owned(),
                );
            }

            Ok(Command::HarklightAck {
                identity: identity(flags)?,
                handle: nonempty(flags, "handle").ok_or("--handle is required")?,
                event: nonempty(flags, "event").ok_or("--event is required")?,
            })
        }
        "harklight-reply" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user"
                            | "as-process"
                            | "handle"
                            | "request"
                            | "in-reply-to"
                            | "body"
                            | "op-id"
                    )
                })
            {
                return Err("invalid Harklight reply flags".to_owned());
            }

            Ok(Command::HarklightReply {
                identity: identity(flags)?,
                handle: nonempty(flags, "handle").ok_or("--handle is required")?,
                request: nonempty(flags, "request").ok_or("--request is required")?,
                in_reply_to: nonempty(flags, "in-reply-to").ok_or("--in-reply-to is required")?,
                body: flags.get("body").cloned().ok_or("--body is required")?,
                op_id: nonempty(flags, "op-id"),
            })
        }
        "harklight-result" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user"
                            | "as-process"
                            | "handle"
                            | "request"
                            | "in-reply-to"
                            | "status"
                            | "op-id"
                    )
                })
            {
                return Err("invalid Harklight result flags".to_owned());
            }

            let status = nonempty(flags, "status").ok_or("--status is required")?;
            if !matches!(status.as_str(), "received" | "applied" | "refused") {
                return Err("--status must be received, applied, or refused".to_owned());
            }

            Ok(Command::HarklightResult {
                identity: identity(flags)?,
                handle: nonempty(flags, "handle").ok_or("--handle is required")?,
                request: nonempty(flags, "request").ok_or("--request is required")?,
                in_reply_to: nonempty(flags, "in-reply-to").ok_or("--in-reply-to is required")?,
                status,
                op_id: nonempty(flags, "op-id"),
            })
        }
        "harklight-follow" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user"
                            | "as-process"
                            | "account"
                            | "ambient"
                            | "message"
                            | "handle"
                    )
                })
            {
                return Err(
                    "usage: tightbeam harklight-follow (--message <id> | --handle <handle>)"
                        .to_owned(),
                );
            }

            let message = nonempty(flags, "message");
            let handle = nonempty(flags, "handle");

            if message.is_some() == handle.is_some() {
                return Err(
                    "usage: tightbeam harklight-follow (--message <id> | --handle <handle>)"
                        .to_owned(),
                );
            }

            Ok(Command::HarklightFollow {
                identity: identity(flags)?,
                message,
                handle,
                account: harklight_item_account(flags)?,
            })
        }
        "harklight-retry" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(
                        flag.as_str(),
                        "as" | "as-user"
                            | "as-process"
                            | "account"
                            | "ambient"
                            | "all"
                            | "message"
                            | "session"
                    )
                })
            {
                return Err(
                    "usage: tightbeam harklight-retry (--all | --message <id> | --session <handle>)"
                        .to_owned(),
                );
            }

            let all = flags.contains_key("all");
            let message = nonempty(flags, "message");
            let handle = nonempty(flags, "session");

            if [all, message.is_some(), handle.is_some()]
                .into_iter()
                .filter(|selected| *selected)
                .count()
                != 1
            {
                return Err(
                    "usage: tightbeam harklight-retry (--all | --message <id> | --session <handle>)"
                        .to_owned(),
                );
            }

            Ok(Command::HarklightRetry {
                identity: identity(flags)?,
                all,
                message,
                handle,
                account: harklight_item_account(flags)?,
            })
        }
        "spawn" => {
            let display_name =
                nonempty(flags, "display").ok_or_else(|| "--display is required".to_owned())?;
            let harness = nonempty(flags, "harness");
            Ok(Command::Spawn {
                identity: identity(flags)?,
                owner_user_id: nonempty(flags, "owner"),
                display_name,
                idempotency_key: nonempty(flags, "key").unwrap_or_else(generated_key),
                archetype: nonempty(flags, "archetype"),
                harness,
                model: named(flags, "model"),
                effort: named(flags, "effort"),
                context: named(flags, "context"),
                handle: nonempty(flags, "name"),
                host: nonempty(flags, "host"),
                work_item_id: nonempty(flags, "work-item"),
                account: nonempty(flags, "account"),
            })
        }
        "list" => Ok(Command::List {
            identity: identity(flags)?,
        }),
        "role-bind" => {
            let role = nonempty(flags, "role");
            let session_key = nonempty(flags, "session");
            let allowed = ["as", "as-user", "as-process", "role", "session"];

            if parsed.positional.len() != 1
                || role.is_none()
                || session_key.is_none()
                || flags.keys().any(|flag| !allowed.contains(&flag.as_str()))
            {
                return Err("usage: tightbeam role-bind --role <name> --session <key>".to_owned());
            }

            Ok(Command::RoleBind {
                identity: identity(flags)?,
                role: role.expect("checked above"),
                session_key: session_key.expect("checked above"),
            })
        }
        "retire" => {
            closed_command_flags(
                "retire",
                flags,
                &[
                    "session",
                    "key",
                    "keep-open-descendants",
                    "acknowledge-loss",
                    "dry-run",
                ],
            )?;
            let session_key = nonempty(flags, "session");
            if parsed.positional.get(1).is_some()
                || session_key.is_none()
                || nonempty(flags, "role").is_some()
                || nonempty(flags, "user").is_some()
            {
                return Err("usage: tightbeam retire --session <key> [--keep-open-descendants] [--acknowledge-loss] [--dry-run] [--key <idempotencyKey>]".to_owned());
            }
            Ok(Command::Retire {
                identity: identity(flags)?,
                session_key: session_key.expect("checked above"),
                idempotency_key: nonempty(flags, "key"),
                keep_open_descendants: flags.contains_key("keep-open-descendants"),
                acknowledge_loss: flags.contains_key("acknowledge-loss"),
                dry_run: flags.contains_key("dry-run"),
            })
        }
        "retire-withdraw" => {
            closed_command_flags("retire-withdraw", flags, &["session", "reason"])?;
            if parsed.positional.len() != 1 {
                return Err(
                    "usage: tightbeam retire-withdraw --session <key> --reason <text>".to_owned(),
                );
            }
            Ok(Command::RetireWithdraw {
                identity: identity(flags)?,
                session_key: nonempty(flags, "session")
                    .ok_or("retire-withdraw requires --session")?,
                reason: nonempty(flags, "reason")
                    .filter(|s| !s.trim().is_empty())
                    .ok_or("retire-withdraw requires a nonempty --reason")?,
            })
        }
        "session-reparent" => {
            if parsed.positional.len() != 1
                || nonempty(flags, "role").is_some()
                || nonempty(flags, "user").is_some()
            {
                return Err("usage: tightbeam session-reparent --session <key> --parent <key> [--assignment <id>] --key <key>".to_owned());
            }
            Ok(Command::SessionReparent {
                identity: identity(flags)?,
                session_key: nonempty(flags, "session").ok_or("--session is required")?,
                parent_session_key: nonempty(flags, "parent").ok_or("--parent is required")?,
                assignment_id: nonempty(flags, "assignment"),
                idempotency_key: nonempty(flags, "key").ok_or("--key is required")?,
            })
        }
        "session-custody-transfer" => {
            if parsed.positional.len() != 1
                || nonempty(flags, "role").is_some()
                || nonempty(flags, "user").is_some()
            {
                return Err("usage: tightbeam session-custody-transfer --from <source> --to <successor> [--parent <parent>] --key <key>".to_owned());
            }
            Ok(Command::SessionCustodyTransfer {
                identity: identity(flags)?,
                from_session_key: nonempty(flags, "from").ok_or("--from is required")?,
                to_session_key: nonempty(flags, "to").ok_or("--to is required")?,
                parent_session_key: nonempty(flags, "parent"),
                idempotency_key: nonempty(flags, "key").ok_or("--key is required")?,
            })
        }
        "session-po-set" => {
            if parsed.positional.len() != 1
                || nonempty(flags, "role").is_some()
                || nonempty(flags, "user").is_some()
            {
                return Err(
                    "usage: tightbeam session-po-set --session <key> --po-role <role> --key <key>"
                        .to_owned(),
                );
            }
            Ok(Command::SessionPoSet {
                identity: identity(flags)?,
                session_key: nonempty(flags, "session").ok_or("--session is required")?,
                po_role: nonempty(flags, "po-role").ok_or("--po-role is required")?,
                idempotency_key: nonempty(flags, "key").ok_or("--key is required")?,
            })
        }
        "session-rename" => {
            let usage = "usage: tightbeam session-rename --session <key> --display-name <label>";

            if parsed.positional.len() != 1
                || flags
                    .keys()
                    .any(|flag| matches!(flag.as_str(), "role" | "user"))
            {
                return Err(usage.to_owned());
            }

            Ok(Command::SessionRename {
                identity: identity(flags)?,
                session_key: nonempty(flags, "session").ok_or("--session is required")?,
                // Preserve an explicitly empty value so the owning system can
                // return the same parameter-specific validation as other rename paths.
                display_name: flags
                    .get("display-name")
                    .cloned()
                    .ok_or("--display-name is required")?,
            })
        }
        "decision-watch" => {
            let usage = "usage: tightbeam decision-watch --as-user <userId>";
            if parsed.positional.len() != 1 || flags.len() != 1 {
                return Err(usage.to_owned());
            }
            let owner = nonempty(flags, "as-user").ok_or_else(|| usage.to_owned())?;
            Ok(Command::DecisionWatch { owner })
        }
        "capacity" => parse_capacity(&parsed),
        "session-connect" => {
            let usage = "usage: tightbeam session-connect --session <sessionKey> [--as-user <userId> | --as-process <name>]";
            if parsed.positional.len() != 1
                || flags
                    .keys()
                    .any(|flag| !matches!(flag.as_str(), "session" | "as-user" | "as-process"))
            {
                return Err(usage.to_owned());
            }
            let session_key = nonempty(flags, "session")
                .ok_or_else(|| "--session requires a non-empty full session key".to_owned())?;
            let identity = match (
                flags.contains_key("as-user"),
                flags.contains_key("as-process"),
            ) {
                (true, false) => {
                    Identity::User(nonempty(flags, "as-user").ok_or_else(|| usage.to_owned())?)
                }
                (false, true) => Identity::Process(
                    nonempty(flags, "as-process").ok_or_else(|| usage.to_owned())?,
                ),
                (false, false) => Identity::Session,
                _ => return Err(usage.to_owned()),
            };
            Ok(Command::SessionConnect {
                identity,
                session_key,
            })
        }
        "tune" => parse_tune(&parsed, flags),
        "assign" => {
            closed_command_flags(
                "assign",
                flags,
                &[
                    "subject",
                    "session",
                    "role",
                    "key",
                    "work-item",
                    "owner",
                    "reviews",
                    "effect-kind",
                    "files",
                    "memento",
                    "succeeds",
                    "parent-assignment",
                ],
            )?;
            let targets = [
                nonempty(flags, "session").map(Target::Session),
                nonempty(flags, "role").map(Target::Role),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>();
            if parsed.positional.get(1).is_some() || targets.len() != 1 {
                return Err("usage: tightbeam assign --subject <text> exactly one of --session <key>, --role <name>".to_owned());
            }
            let subject =
                nonempty(flags, "subject").ok_or_else(|| "--subject is required".to_owned())?;
            let files = nonempty(flags, "files")
                .map(|encoded| {
                    serde_json::from_str::<Vec<String>>(&encoded).map_err(|error| {
                        format!("--files must be a JSON array of strings: {error}")
                    })
                })
                .transpose()?;
            Ok(Command::Assign {
                identity: identity(flags)?,
                mementos: inline_mementos(&parsed)?,
                subject,
                target: targets.into_iter().next().expect("exactly one target"),
                idempotency_key: nonempty(flags, "key"),
                work_item_id: nonempty(flags, "work-item"),
                owner_user_id: nonempty(flags, "owner"),
                reviews: nonempty(flags, "reviews"),
                effect_kind: nonempty(flags, "effect-kind"),
                files,
                succeeds: nonempty(flags, "succeeds"),
                parent_assignment: flags.get("parent-assignment").cloned(),
            })
        }
        "dispatch" => {
            closed_command_flags(
                "dispatch",
                flags,
                &[
                    "to",
                    "holder",
                    "subject",
                    "brief",
                    "work-item",
                    "owner",
                    "effect-kind",
                    "workdir-root",
                    "memento",
                    "key",
                    "succeeds",
                    "parent-assignment",
                ],
            )?;
            let holders = [nonempty(flags, "to"), nonempty(flags, "holder")]
                .into_iter()
                .flatten()
                .collect::<Vec<_>>();
            if parsed.positional.get(1).is_some() || holders.len() != 1 {
                return Err("usage: tightbeam dispatch (--to <sessionKey> | --holder <sessionKey>) --subject <text> --brief <text>".to_owned());
            }
            let subject =
                nonempty(flags, "subject").ok_or_else(|| "--subject is required".to_owned())?;
            let brief = nonempty(flags, "brief").ok_or_else(|| "--brief is required".to_owned())?;
            Ok(Command::Dispatch {
                identity: identity(flags)?,
                mementos: inline_mementos(&parsed)?,
                subject,
                holder: holders.into_iter().next().expect("exactly one holder"),
                work_item_id: nonempty(flags, "work-item"),
                owner_user_id: nonempty(flags, "owner"),
                effect_kind: nonempty(flags, "effect-kind"),
                workdir_root: nonempty(flags, "workdir-root"),
                brief,
                idempotency_key: nonempty(flags, "key"),
                succeeds: nonempty(flags, "succeeds"),
                parent_assignment: flags.get("parent-assignment").cloned(),
            })
        }
        "ask" => {
            let targets = [
                nonempty(flags, "session").map(Target::Session),
                nonempty(flags, "role").map(Target::Role),
                nonempty(flags, "user").map(Target::User),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>();
            if parsed.positional.len() != 1 || targets.len() != 1 {
                return Err("usage: tightbeam ask (--session <key> | --role <name> | --user <id>) --question <text> [--about <assignment>]".to_owned());
            }
            Ok(Command::Ask {
                identity: identity(flags)?,
                target: targets.into_iter().next().unwrap(),
                question: nonempty(flags, "question")
                    .ok_or_else(|| "--question is required".to_owned())?,
                assignment_id: nonempty(flags, "about"),
            })
        }
        "answer" | "return" => {
            if parsed.positional.len() != 1
                || ["session", "role", "user"]
                    .iter()
                    .any(|key| flags.contains_key(*key))
            {
                return Err("answer and return require --request and no target".to_owned());
            }
            let request_id =
                nonempty(flags, "request").ok_or_else(|| "--request is required".to_owned())?;
            if parsed.positional[0] == "answer" {
                Ok(Command::Answer {
                    identity: identity(flags)?,
                    request_id,
                    answer: nonempty(flags, "answer")
                        .ok_or_else(|| "--answer is required".to_owned())?,
                })
            } else {
                Ok(Command::Return {
                    identity: identity(flags)?,
                    request_id,
                    reason: nonempty(flags, "reason")
                        .ok_or_else(|| "--reason is required".to_owned())?,
                })
            }
        }
        "rule" => {
            let role = nonempty(flags, "role");
            let usage = "usage: tightbeam rule set --role <name> --file <toml> | rule withdraw --role <name> --name <rule> | rule show [--role <name>] [--session <key>]";
            let required_role = || role.clone().ok_or_else(|| "--role is required".to_owned());

            match parsed.positional.as_slice() {
                [_, operation] if operation == "set" => Ok(Command::SavedRuleSet {
                    identity: identity(flags)?,
                    role: required_role()?,
                    file: nonempty(flags, "file").ok_or_else(|| "--file is required".to_owned())?,
                }),
                [_, operation] if operation == "withdraw" => Ok(Command::SavedRuleWithdraw {
                    identity: identity(flags)?,
                    role: required_role()?,
                    name: nonempty(flags, "name").ok_or_else(|| "--name is required".to_owned())?,
                }),
                [_, operation] if operation == "show" => Ok(Command::SavedRuleShow {
                    identity: identity(flags)?,
                    role,
                    session: nonempty(flags, "session"),
                }),
                _ => Err(usage.to_owned()),
            }
        }
        "operator-ask" => {
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam operator-ask --question <q> [--project <product>] (--assignment <asgId> | --work-item <wiId>) [--note <t>] [--options a,b,c] [--deadline <dur>] [--supersedes <dr_id>]".to_owned());
            }
            let question =
                nonempty(flags, "question").ok_or_else(|| "--question is required".to_owned())?;
            let project = nonempty(flags, "project");
            let assignment_id = nonempty(flags, "assignment");
            let work_item_id = nonempty(flags, "work-item");
            if assignment_id.is_none() && work_item_id.is_none() {
                return Err(
                    "--assignment or --work-item is required: name the work this decision serves"
                        .to_owned(),
                );
            }
            let options = flags
                .get("options")
                .map(|value| value.split(',').map(str::to_owned).collect::<Vec<_>>());
            let deadline_ms = flags
                .get("deadline")
                .map(|value| parse_duration("deadline", value))
                .transpose()?;
            Ok(Command::OperatorAsk {
                identity: identity(flags)?,
                question,
                note: nonempty(flags, "note"),
                options,
                project,
                assignment_id,
                work_item_id,
                deadline_ms,
                supersedes: nonempty(flags, "supersedes"),
            })
        }
        "operator-rule" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam operator-rule <dr_id> (--decision <label> | --response <text>) [--rationale <text>]".to_owned());
            }
            let decision = flags.get("decision").cloned();
            let response = flags.get("response").cloned();
            if decision.is_some() == response.is_some() {
                return Err(
                    "operator-rule requires exactly one of --decision or --response".to_owned(),
                );
            }
            Ok(Command::OperatorRule {
                identity: identity(flags)?,
                request_id: parsed.positional[1].clone(),
                decision,
                response,
                rationale: nonempty(flags, "rationale"),
                harklight_message: nonempty(flags, "harklight-message"),
                harklight_revision: nonempty(flags, "harklight-revision"),
                harklight_answered_at: nonempty(flags, "harklight-answered-at"),
            })
        }
        "operator-withdraw" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam operator-withdraw <dr_id> --reason <text>".to_owned());
            }
            Ok(Command::OperatorWithdraw {
                identity: identity(flags)?,
                request_id: parsed.positional[1].clone(),
                reason: nonempty(flags, "reason")
                    .ok_or_else(|| "--reason is required".to_owned())?,
            })
        }
        "decision-requests-catchup" => {
            const USAGE: &str = "usage: tightbeam decision-requests-catchup --as-user <id> [--limit <1..100>] [--cursor '<nextCursor JSON>']";
            const FLAGS: &[&str] = &["as-user", "limit", "cursor"];
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| !FLAGS.contains(&flag.as_str()))
                || FLAGS.iter().any(|flag| parsed.duplicates.contains(*flag))
                || nonempty(flags, "as-user").is_none()
            {
                return Err(USAGE.to_owned());
            }

            let limit = flags
                .get("limit")
                .map(|value| {
                    value
                        .parse::<u32>()
                        .ok()
                        .filter(|count| (1..=100).contains(count))
                        .ok_or_else(|| "--limit must be an integer from 1 to 100".to_owned())
                })
                .transpose()?;

            let cursor = flags
                .get("cursor")
                .map(|value| {
                    let error = || {
                        "--cursor must be the nextCursor JSON object with raisedAt and requestId"
                            .to_owned()
                    };
                    let cursor: serde_json::Value =
                        serde_json::from_str(value).map_err(|_| error())?;
                    let fields = cursor.as_object().ok_or_else(error)?;
                    if fields.len() != 2
                        || fields
                            .get("raisedAt")
                            .and_then(serde_json::Value::as_i64)
                            .is_none()
                        || !fields
                            .get("requestId")
                            .and_then(serde_json::Value::as_str)
                            .is_some_and(|id| !id.is_empty())
                    {
                        return Err(error());
                    }
                    Ok(cursor.to_string())
                })
                .transpose()?;

            Ok(Command::DecisionRequestsCatchup {
                identity: identity(flags)?,
                limit,
                cursor,
            })
        }
        "decision-requests" => {
            if parsed.positional.len() != 1 {
                return Err(
                    "usage: tightbeam decision-requests [--status open|ruled|consumed|withdrawn|superseded|returned|all]".to_owned(),
                );
            }
            Ok(Command::DecisionRequests {
                identity: identity(flags)?,
                status: nonempty(flags, "status"),
            })
        }
        "harklight-briefings-catchup" => {
            if parsed.positional.len() != 1
                || flags.keys().any(|flag| {
                    !matches!(flag.as_str(), "as" | "as-user" | "as-process" | "limit" | "rule")
                })
                || parsed.duplicates.contains("limit")
                || parsed.duplicates.contains("rule")
                || (flags.contains_key("rule") && nonempty(flags, "rule").is_none())
            {
                return Err(
                    "usage: tightbeam harklight-briefings-catchup [--limit <count>] [--rule <name>]".to_owned(),
                );
            }

            let limit = nonempty(flags, "limit")
                .map(|value| {
                    value
                        .parse::<u32>()
                        .map_err(|_| "--limit must be a nonnegative integer".to_owned())
                })
                .transpose()?;

            Ok(Command::HarklightBriefingsCatchup {
                identity: identity(flags)?,
                limit,
                rule: nonempty(flags, "rule"),
            })
        }
        "decision-request" => {
            const ALLOWED: &[&str] = &["request", "as", "as-user", "as-process"];
            let request_id = nonempty(flags, "request");
            if parsed.positional.len() != 1
                || !request_id
                    .as_deref()
                    .is_some_and(complete_decision_request_id)
                || parsed.duplicates.contains("request")
                || flags.keys().any(|flag| !ALLOWED.contains(&flag.as_str()))
            {
                return Err(
                    "usage: tightbeam decision-request --request <decisionRequestId>".to_owned(),
                );
            }
            Ok(Command::DecisionRequest {
                identity: identity(flags)?,
                request_id: request_id.expect("checked above"),
            })
        }
        "assignment-stop-turn" => {
            let usage = "usage: tightbeam assignment-stop-turn <assignmentId> --reason \"<why>\"";
            const ALLOWED: &[&str] = &["reason", "as", "as-user", "as-process"];
            if parsed.positional.len() != 2
                || parsed.duplicates.contains("reason")
                || flags.keys().any(|flag| !ALLOWED.contains(&flag.as_str()))
            {
                return Err(usage.to_owned());
            }
            let reason = nonempty(flags, "reason").ok_or_else(|| usage.to_owned())?;
            Ok(Command::AssignmentStopTurn {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
                reason,
            })
        }
        "cancel-turn" => {
            let usage = "usage: tightbeam cancel-turn --session <key>";
            const ALLOWED: &[&str] = &["session", "as", "as-user", "as-process"];
            if parsed.positional.len() != 1
                || parsed.duplicates.contains("session")
                || parsed.duplicates.contains("as-user")
                || flags.keys().any(|flag| !ALLOWED.contains(&flag.as_str()))
            {
                return Err(usage.to_owned());
            }
            Ok(Command::CancelTurn {
                identity: identity(flags)?,
                session_key: nonempty(flags, "session").ok_or_else(|| usage.to_owned())?,
            })
        }
        "revoke-assignment" => {
            let usage = "usage: tightbeam revoke-assignment <assignmentId> --reason \"...\"";
            if parsed.positional.len() != 2 || parsed.duplicates.contains("reason") {
                return Err(usage.to_owned());
            }
            let reason = nonempty(flags, "reason").ok_or_else(|| usage.to_owned())?;
            Ok(Command::RevokeAssignment {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
                reason,
            })
        }
        "assignment-opener-accept" => {
            let usage =
                "usage: tightbeam assignment-opener-accept <assignmentId> [--to <sessionKey>]";
            if parsed.positional.len() != 2
                || parsed.duplicates.contains("to")
                || nonempty(flags, "role").is_some()
                || nonempty(flags, "user").is_some()
            {
                return Err(usage.to_owned());
            }
            Ok(Command::AssignmentOpenerAccept {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
                to_session_key: nonempty(flags, "to"),
            })
        }
        "reopen-assignment" => {
            let usage = "usage: tightbeam reopen-assignment <assignmentId> --reason <reason>";
            if parsed.positional.len() != 2 {
                return Err(usage.to_owned());
            }
            let reason = nonempty(flags, "reason").ok_or_else(|| usage.to_owned())?;
            Ok(Command::ReopenAssignment {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
                reason,
            })
        }
        "repair-assignment" => {
            let usage = "usage: tightbeam repair-assignment <assignmentId> --action tune|restart|rerun|resume|relaunch --key <key> [--model <model> --effort <tier> --context <window>] [--outcome not-completed] [--turn <seq>]";
            let action = nonempty(flags, "action");
            let key = nonempty(flags, "key");
            let allowed = ["tune", "restart", "rerun", "resume", "relaunch"];
            if parsed.positional.len() != 2
                || action
                    .as_ref()
                    .is_none_or(|value| !allowed.contains(&value.as_str()))
                || key.is_none()
            {
                return Err(usage.to_owned());
            }
            if nonempty(flags, "outcome").is_some_and(|value| value != "not-completed") {
                return Err("--outcome must be not-completed".to_owned());
            }
            Ok(Command::RepairAssignment {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
                action: action.expect("checked above"),
                model: nonempty(flags, "model"),
                effort: nonempty(flags, "effort"),
                context: nonempty(flags, "context"),
                outcome: nonempty(flags, "outcome"),
                turn_seq: nonempty(flags, "turn")
                    .map(|value| js_number_json(number_coercion(&value))),
                idempotency_key: key.expect("checked above"),
            })
        }
        "assignment-commitref-correct" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam assignment-commitref-correct <assignmentId> --commit-refs <json> --evidence <artifactId> --reason <text> --key <idempotencyKey>".to_owned());
            }
            let commit_refs = nonempty(flags, "commit-refs")
                .ok_or_else(|| "--commit-refs is required".to_owned())
                .and_then(|encoded| {
                    serde_json::from_str::<Vec<serde_json::Value>>(&encoded)
                        .map_err(|error| format!("--commit-refs must be a JSON array: {error}"))
                })?;
            Ok(Command::AssignmentCommitRefCorrect {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
                commit_refs,
                reason: nonempty(flags, "reason")
                    .ok_or_else(|| "--reason is required".to_owned())?,
                evidence_artifact_id: nonempty(flags, "evidence")
                    .ok_or_else(|| "--evidence is required".to_owned())?,
                idempotency_key: nonempty(flags, "key")
                    .ok_or_else(|| "--key is required".to_owned())?,
            })
        }
        "work-item-create" => {
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam work-item-create --title <title> [--spec-ref <name> --spec-sha256 <hex>]".to_owned());
            }
            let spec_ref_name = nonempty(flags, "spec-ref");
            let spec_ref_sha256 = nonempty(flags, "spec-sha256");
            let spec_ref_present = flags.contains_key("spec-ref");
            let spec_sha_present = flags.contains_key("spec-sha256");
            if spec_ref_present != spec_sha_present
                || (spec_ref_present && (spec_ref_name.is_none() || spec_ref_sha256.is_none()))
            {
                return Err(
                    "usage: --spec-ref and --spec-sha256 must be supplied together".to_owned(),
                );
            }
            Ok(Command::WorkItemCreate {
                identity: identity(flags)?,
                owner_user_id: nonempty(flags, "owner"),
                mementos: inline_mementos(&parsed)?,
                title: nonempty(flags, "title").ok_or_else(|| "--title is required".to_owned())?,
                spec_ref_name,
                spec_ref_sha256,
                priority: priority_flag(flags)?,
                idempotency_key: nonempty(flags, "key"),
            })
        }
        "work-item-handoff" => {
            let usage = "usage: tightbeam work-item-handoff (--work-item <workItemId> | --title \"<title>\") --delivery-owner <sessionKey> --brief \"<text>\" [--assignment <assignmentId>]";
            const ALLOWED: &[&str] = &[
                "work-item",
                "title",
                "delivery-owner",
                "owner",
                "brief",
                "assignment",
                "as",
                "as-user",
                "as-process",
            ];

            if parsed.positional.len() != 1
                || flags.keys().any(|flag| !ALLOWED.contains(&flag.as_str()))
                || [
                    "work-item",
                    "title",
                    "delivery-owner",
                    "brief",
                    "assignment",
                ]
                .iter()
                .any(|flag| parsed.missing_values.contains(*flag))
            {
                return Err(usage.to_owned());
            }

            let work_item_id = nonempty(flags, "work-item");
            let title = nonempty(flags, "title");
            if work_item_id.is_some() == title.is_some() {
                return Err(usage.to_owned());
            }

            let delivery_owner = nonempty(flags, "delivery-owner")
                .filter(|value| !value.trim().is_empty())
                .ok_or_else(|| "--delivery-owner must be a non-blank session key".to_owned())?;
            let brief = nonempty(flags, "brief")
                .filter(|value| !value.trim().is_empty())
                .ok_or_else(|| "--brief must be non-blank text".to_owned())?;

            let assignment_id = nonempty(flags, "assignment");
            if flags.contains_key("assignment")
                && (work_item_id.is_none() || assignment_id.is_none())
            {
                return Err(
                    "--assignment requires an existing work item and assignment ID".to_owned(),
                );
            }

            Ok(Command::WorkItemHandoff {
                identity: identity(flags)?,
                owner_user_id: nonempty(flags, "owner"),
                work_item_id,
                title,
                delivery_owner,
                assignment_id,
                brief,
            })
        }
        "work-item-update" => {
            let metadata_usage = "usage: tightbeam work-item-update <workItemId> [--title \"...\"] [--spec-ref <name>] [--spec-sha256 <hex>] [--clear-spec-ref] [--delivery-owner <sessionKey> | --clear-delivery-owner] [--priority <0..8>]";
            let body_usage = "usage: tightbeam work-item-update <workItemId> (--body <text> | --body=<text> | --clear-body)";

            if !parsed.body_operations().is_empty() {
                const BODY_ALLOWED: &[&str] =
                    &["body", "clear-body", "as", "as-user", "as-process"];

                if parsed.positional.len() != 2
                    || parsed.body_operations().len() != 1
                    || flags
                        .keys()
                        .any(|flag| !BODY_ALLOWED.contains(&flag.as_str()))
                {
                    return Err(body_usage.to_owned());
                }

                let (body, clear_body) = match &parsed.body_operations()[0] {
                    BodyUpdateOperation::Replace(body) => (Some(body.clone()), false),
                    BodyUpdateOperation::Clear => (None, true),
                    BodyUpdateOperation::MissingReplacement => {
                        return Err(body_usage.to_owned());
                    }
                };

                return Ok(Command::WorkItemUpdate {
                    identity: identity(flags)?,
                    work_item_id: parsed.positional[1].clone(),
                    title: None,
                    spec_ref_name: None,
                    spec_ref_sha256: None,
                    clear_spec_ref: false,
                    delivery_owner: None,
                    clear_delivery_owner: false,
                    priority: None,
                    body,
                    clear_body,
                });
            }

            const ALLOWED: &[&str] = &[
                "title",
                "spec-ref",
                "spec-sha256",
                "clear-spec-ref",
                "delivery-owner",
                "clear-delivery-owner",
                "priority",
                "as",
                "as-user",
                "as-process",
            ];

            if parsed.positional.len() != 2
                || flags.keys().any(|flag| !ALLOWED.contains(&flag.as_str()))
            {
                return Err(metadata_usage.to_owned());
            }

            if [
                "title",
                "spec-ref",
                "spec-sha256",
                "priority",
                "delivery-owner",
            ]
            .iter()
            .any(|flag| parsed.missing_values.contains(*flag))
            {
                return Err(metadata_usage.to_owned());
            }

            let clear_delivery_owner = flags.contains_key("clear-delivery-owner");
            let delivery_owner = flags.get("delivery-owner").cloned();
            if (clear_delivery_owner && delivery_owner.is_some())
                || delivery_owner
                    .as_ref()
                    .is_some_and(|owner| owner.trim().is_empty())
            {
                return Err(metadata_usage.to_owned());
            }

            let clear_spec_ref = flags.contains_key("clear-spec-ref");
            let spec_ref_present = flags.contains_key("spec-ref");
            let spec_sha_present = flags.contains_key("spec-sha256");

            if clear_spec_ref && (spec_ref_present || spec_sha_present) {
                return Err(
                    "usage: --clear-spec-ref conflicts with --spec-ref and --spec-sha256"
                        .to_owned(),
                );
            }

            Ok(Command::WorkItemUpdate {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
                title: flags.get("title").cloned(),
                spec_ref_name: flags.get("spec-ref").cloned(),
                spec_ref_sha256: flags.get("spec-sha256").cloned(),
                clear_spec_ref,
                delivery_owner,
                clear_delivery_owner,
                priority: priority_flag(flags)?,
                body: None,
                clear_body: false,
            })
        }
        "work-item-wait" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam work-item-wait <workItemId> (--assignment <id>|--decision <id>|--when-fact <kind> --when-scope <scope>) [--fallback-after <duration>] --wait-reason <reason>".to_owned());
            }
            let assignment = nonempty(flags, "assignment");
            let decision = nonempty(flags, "decision");
            let condition_kind = nonempty(flags, "when-fact");
            let condition_scope = nonempty(flags, "when-scope");
            if [
                assignment.is_some(),
                decision.is_some(),
                condition_kind.is_some(),
            ]
            .into_iter()
            .filter(|v| *v)
            .count()
                != 1
                || condition_kind.is_some() != condition_scope.is_some()
            {
                return Err(
                    "name exactly one --assignment, --decision, or --when-fact with --when-scope"
                        .to_owned(),
                );
            }
            let wait_reason = nonempty(flags, "wait-reason").ok_or("--wait-reason is required")?;
            let fallback = nonempty(flags, "fallback-after")
                .map(|value| parse_duration("fallback-after", &value))
                .transpose()?;
            if condition_kind.is_some() && fallback.is_none() {
                return Err("event waits require --fallback-after".to_owned());
            }
            Ok(Command::WorkItemWait {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
                assignment,
                decision,
                condition_kind,
                condition_scope,
                after_ms: fallback,
                wait_reason,
            })
        }
        "work-item-wait-withdraw" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam work-item-wait-withdraw <workItemId>".to_owned());
            }
            Ok(Command::WorkItemWaitWithdraw {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
            })
        }
        "work-item-get" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam work-item-get <workItemId>".to_owned());
            }
            Ok(Command::WorkItemGet {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
            })
        }
        "work-item-trace" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam work-item-trace <workItemId>".to_owned());
            }
            Ok(Command::WorkItemTrace {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
            })
        }
        "attend" => {
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam attend [--high]".to_owned());
            }
            Ok(Command::Attend {
                identity: identity(flags)?,
                high: flags.contains_key("high"),
            })
        }
        "breathing" => {
            let usage = "usage: tightbeam breathing session|assignment|work-item <id>";
            if parsed.positional.len() != 3
                || !["session", "assignment", "work-item"].contains(&parsed.positional[1].as_str())
                || parsed.positional[2].is_empty()
            {
                return Err(usage.to_owned());
            }
            Ok(Command::Breathing {
                identity: identity(flags)?,
                target_kind: parsed.positional[1].clone(),
                target_id: parsed.positional[2].clone(),
            })
        }
        "transcript" => {
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam transcript (--session <key> | --name <displayName>) [--before <messageId> | --after <messageId>] [--limit <n>]".to_owned());
            }
            let session = nonempty(flags, "session");
            let name = nonempty(flags, "name");
            // A name resolves to a CHOICE, never to content, so the two flags
            // are separate and never guessed between.
            if session.is_some() == name.is_some() {
                return Err(
                    "transcript requires exactly one of --session <key> or --name <displayName>"
                        .to_owned(),
                );
            }
            let before = nonempty(flags, "before");
            let after = nonempty(flags, "after");
            if before.is_some() && after.is_some() {
                return Err("transcript takes at most one of --before or --after".to_owned());
            }
            for flag in ["role", "since", "format"] {
                if flags.contains_key(flag) && nonempty(flags, flag).is_none() {
                    return Err(format!("--{flag} requires a value"));
                }
            }
            let roles: Vec<String> = parsed
                .repeated
                .get("role")
                .into_iter()
                .flatten()
                .flat_map(|value| value.split(','))
                .map(|role| role.trim().to_owned())
                .collect();
            if roles
                .iter()
                .any(|role| !["user", "assistant", "system", "tool"].contains(&role.as_str()))
            {
                return Err("--role requires user, assistant, system, or tool".to_owned());
            }
            let format = nonempty(flags, "format").unwrap_or_else(|| "json".to_owned());
            if !["json", "text"].contains(&format.as_str()) {
                return Err("--format requires json or text".to_owned());
            }
            if name.is_some() && format == "text" {
                return Err(
                    "--format text requires --session; use JSON name lookup to choose a session"
                        .to_owned(),
                );
            }
            Ok(Command::Transcript {
                roles,
                no_notices: flags.contains_key("no-notices"),
                since: nonempty(flags, "since"),
                text: format == "text",
                identity: identity(flags)?,
                session,
                name,
                before,
                after,
                // Same numeric coercion the other numeric flags use, rendered as
                // a JSON number so the handler receives an integer, not a string.
                limit: nonempty(flags, "limit")
                    .map(|value| js_number_json(number_coercion(&value))),
            })
        }
        "execution-map" => {
            if parsed.positional.len() != 1 {
                return Err(TOPLINES_USAGE.to_owned());
            }
            Ok(Command::Toplines {
                identity: identity(flags)?,
                filters: topline_filters(flags)?,
                tree: flags.contains_key("tree"),
            })
        }
        "execution-map-select" => {
            if parsed.positional.len() != 1 {
                return Err(TOPLINE_USAGE.to_owned());
            }
            let under = nonempty(flags, "under");
            // Two different selections, never guessed between: --under walks the
            // causal forest, --assignments names an explicit assignment set.
            let assignments = flags.get("assignments").map(|value| {
                value
                    .split(',')
                    .map(str::trim)
                    .filter(|id| !id.is_empty())
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            });
            let selection = match (under, assignments) {
                (Some(_), Some(_)) | (None, None) => {
                    return Err(
                        "execution-map-select requires exactly one of --under <workItemId> or --assignments <id,...>"
                            .to_owned(),
                    )
                }
                // Empty input is a USAGE error, not an empty result: the caller
                // named a set and named nothing in it.
                (None, Some(ids)) if ids.is_empty() => {
                    return Err("--assignments requires at least one assignment id".to_owned())
                }
                (None, Some(ids)) => {
                    // Refuse EARLY and LOUDLY. Accepting a filter here and dropping
                    // it later would promise a narrowing the contract cannot make:
                    // `--assignments X --state closed` would happily return an OPEN
                    // item. Naming the offered flags beats a generic usage line.
                    let offered = ROSTER_FILTER_FLAGS
                        .iter()
                        .filter(|flag| flags.contains_key(**flag))
                        .map(|flag| format!("--{flag}"))
                        .collect::<Vec<_>>();
                    if !offered.is_empty() {
                        return Err(format!(
                            "--assignments selects an explicit assignment set and takes no roster filters; drop {}",
                            offered.join(", ")
                        ));
                    }
                    ToplineSelection::Assignments(ids)
                }
                (Some(work_item_id), None) => ToplineSelection::Under {
                    work_item_id,
                    filters: topline_filters(flags)?,
                },
            };
            Ok(Command::Topline {
                identity: identity(flags)?,
                selection,
            })
        }
        "toplines" => {
            closed_command_flags("toplines", flags, &["state"])?;
            if parsed.positional.len() != 1 {
                return Err(DURABLE_TOPLINES_USAGE.to_owned());
            }
            let state = nonempty(flags, "state");
            if let Some(value) = &state {
                if !matches!(value.as_str(), "open" | "closed" | "all") {
                    return Err(DURABLE_TOPLINES_USAGE.to_owned());
                }
            }
            Ok(Command::DurableToplines {
                identity: identity(flags)?,
                state,
            })
        }
        "topline" => {
            closed_command_flags("topline", flags, &["history"])?;
            if parsed.positional.len() != 2 {
                return Err(DURABLE_TOPLINE_USAGE.to_owned());
            }
            Ok(Command::DurableTopline {
                identity: identity(flags)?,
                topline_id: parsed.positional[1].clone(),
                history: flags.contains_key("history"),
            })
        }
        verb @ ("topline-create"
        | "topline-update"
        | "topline-close"
        | "topline-reopen"
        | "topline-link-work"
        | "topline-unlink-work"
        | "topline-concern-create"
        | "topline-concern-link-work"
        | "topline-concern-unlink-work"
        | "topline-work-leave-unlinked") => topline_mutation(verb, &parsed.positional, flags),
        "topline-placement-list" => {
            closed_command_flags("topline-placement-list", flags, &["state"])?;
            if parsed.positional.len() != 1 {
                return Err(
                    "usage: tightbeam topline-placement-list [--state pending|resolved|all]"
                        .to_owned(),
                );
            }
            let state = nonempty(flags, "state");
            if !matches!(
                state.as_deref(),
                None | Some("pending" | "resolved" | "all")
            ) {
                return Err(
                    "usage: tightbeam topline-placement-list [--state pending|resolved|all]"
                        .to_owned(),
                );
            }
            Ok(Command::ToplineMutation {
                identity: identity(flags)?,
                verb: "topline-placement-list".to_owned(),
                params: state
                    .map(|value| vec![("state".to_owned(), value)])
                    .unwrap_or_default(),
            })
        }
        "work-item-icebox" => {
            if parsed.positional.len() != 2 {
                return Err(
                    "usage: tightbeam work-item-icebox <workItemId> --reason <text>".to_owned(),
                );
            }
            let reason = nonempty(flags, "reason")
                .filter(|value| !value.trim().is_empty())
                .ok_or_else(|| "--reason is required and must be non-empty".to_owned())?;
            Ok(Command::WorkItemIcebox {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
                reason,
            })
        }
        "work-item-reopen" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam work-item-reopen <workItemId>".to_owned());
            }
            Ok(Command::WorkItemReopen {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
            })
        }
        "work-item-close" => {
            let reason = flags.get("reason");
            if parsed.positional.len() != 2
                || parsed.missing_values.contains("reason")
                || parsed.duplicates.contains("reason")
                || reason.is_some_and(|value| {
                    !matches!(value.as_str(), "completed" | "canceled" | "superseded")
                })
            {
                return Err("usage: tightbeam work-item-close <workItemId> [--reason completed|canceled|superseded]".to_owned());
            }
            Ok(Command::WorkItemClose {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
                reason: reason.cloned(),
            })
        }
        "work-item-fail" => {
            if parsed.positional.len() != 2 {
                return Err(
                    "usage: tightbeam work-item-fail <workItemId> [--reason <text>]".to_owned(),
                );
            }
            Ok(Command::WorkItemFail {
                identity: identity(flags)?,
                work_item_id: parsed.positional[1].clone(),
                reason: nonempty(flags, "reason"),
            })
        }
        "attest" => {
            let assignment_id =
                parsed.positional.get(1).cloned().ok_or_else(|| {
                    "usage: tightbeam attest <assignmentId> --kind <kind>".to_owned()
                })?;
            let kind = nonempty(flags, "kind").ok_or_else(|| "--kind is required".to_owned())?;
            let verdict = nonempty(flags, "verdict");
            if kind == "verdict" && verdict.is_none() {
                return Err("--verdict is required when --kind is verdict".to_owned());
            }
            if kind != "verdict" && verdict.is_some() {
                return Err("--verdict is only valid when --kind is verdict".to_owned());
            }
            let commit_refs = nonempty(flags, "commit-refs")
                .map(|encoded| {
                    serde_json::from_str::<Vec<serde_json::Value>>(&encoded)
                        .map_err(|error| format!("--commit-refs must be a JSON array: {error}"))
                })
                .transpose()?;
            let artifact_id = nonempty(flags, "artifact");
            let content_sha256 = nonempty(flags, "sha256");
            if artifact_id.is_some() != content_sha256.is_some() {
                return Err("--artifact and --sha256 must be supplied together".to_owned());
            }
            if kind != "verdict" && artifact_id.is_some() {
                return Err(
                    "--artifact and --sha256 are only valid when --kind is verdict".to_owned(),
                );
            }
            let release_fact_kind = nonempty(flags, "release-fact-kind");
            let release_fact_scope = nonempty(flags, "release-fact-scope");
            let release_fact_principal_ref = nonempty(flags, "release-fact-principal-ref");
            let release_count = [
                release_fact_kind.as_ref(),
                release_fact_scope.as_ref(),
                release_fact_principal_ref.as_ref(),
            ]
            .iter()
            .filter(|value| value.is_some())
            .count();
            if release_count != 0 && release_count != 3 {
                return Err("--release-fact-kind, --release-fact-scope, and --release-fact-principal-ref must be supplied together".to_owned());
            }
            if kind != "cannot-proceed" && release_count != 0 {
                return Err(
                    "release fact flags are only valid when --kind is cannot-proceed".to_owned(),
                );
            }
            let note = nonempty(flags, "note");
            if kind == "cannot-proceed" && note.is_none() {
                return Err("--note is required when --kind is cannot-proceed".to_owned());
            }
            let artifact_id = nonempty(flags, "artifact");
            let content_sha256 = nonempty(flags, "sha256");
            let wait_id = nonempty(flags, "wait");
            if artifact_id.is_some() != content_sha256.is_some() {
                return Err("--artifact and --sha256 must be supplied together".to_owned());
            }
            if kind != "verdict" && artifact_id.is_some() {
                return Err(
                    "--artifact and --sha256 are only valid when --kind is verdict".to_owned(),
                );
            }
            if kind != "verdict" && wait_id.is_some() {
                return Err("--wait is only valid when --kind is verdict".to_owned());
            }
            Ok(Command::Attest {
                identity: identity(flags)?,
                mementos: inline_mementos(&parsed)?,
                assignment_id,
                kind,
                verdict,
                note,
                commit_refs,
                artifact_id,
                content_sha256,
                wait_id,
                release_fact_kind,
                release_fact_scope,
                release_fact_principal_ref,
            })
        }
        "memento-set" => {
            closed_command_flags("memento-set", flags, &["record", "name", "value", "clear"])?;
            let values = parsed.repeated.get("value").cloned().unwrap_or_default();
            let clear = flags.contains_key("clear");
            if parsed.positional.len() != 1
                || clear == !values.is_empty()
                || parsed.duplicates.iter().any(|flag| flag != "value")
                || values.iter().any(String::is_empty)
            {
                return Err("usage: tightbeam memento-set --record <kind>:<id> --name <name> (--value <value>... | --clear)".to_owned());
            }
            Ok(Command::MementoSet {
                identity: identity(flags)?,
                record: nonempty(flags, "record").ok_or("--record is required")?,
                name: nonempty(flags, "name").ok_or("--name is required")?,
                values,
                clear,
            })
        }
        "mementos" => {
            closed_command_flags(
                "mementos",
                flags,
                &["record", "history", "name", "limit", "cursor"],
            )?;
            let history = flags.contains_key("history");
            if parsed.positional.len() != 1
                || !parsed.duplicates.is_empty()
                || (!history
                    && ["name", "limit", "cursor"]
                        .iter()
                        .any(|flag| flags.contains_key(*flag)))
            {
                return Err("history options require mementos --history".to_owned());
            }
            let limit = flags
                .get("limit")
                .map(|value| {
                    value
                        .parse::<i64>()
                        .map_err(|_| "--limit requires a positive integer".to_owned())
                })
                .transpose()?;
            Ok(Command::Mementos {
                identity: identity(flags)?,
                record: nonempty(flags, "record").ok_or("--record is required")?,
                history,
                name: nonempty(flags, "name"),
                limit,
                cursor: nonempty(flags, "cursor"),
            })
        }
        "attests" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam attests <assignmentId>".to_owned());
            }
            Ok(Command::Attests {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
            })
        }
        "check-attest" => {
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam check-attest <attestId>".to_owned());
            }
            Ok(Command::CheckAttest {
                identity: identity(flags)?,
                attest_id: parsed.positional[1].clone(),
            })
        }
        "assignment-get" => {
            if parsed.positional.len() != 2 {
                return Err(
                    "usage: tightbeam assignment-get <assignmentId> [--fact-id <id>]".to_owned(),
                );
            }
            let fact_id = match flags.get("fact-id") {
                None => None,
                Some(value) => {
                    let id = value
                        .parse::<i64>()
                        .map_err(|_| "--fact-id must be a positive integer".to_owned())?;
                    Some(id)
                }
            };
            Ok(Command::AssignmentGet {
                identity: identity(flags)?,
                assignment_id: parsed.positional[1].clone(),
                fact_id,
            })
        }
        "assignments" => {
            let targets = [
                nonempty(flags, "session").map(Target::Session),
                nonempty(flags, "role").map(Target::Role),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>();
            if parsed.positional.get(1).is_some() || targets.len() > 1 {
                return Err("usage: tightbeam assignments [--session <key> | --role <name>] [--state <state>]".to_owned());
            }
            Ok(Command::Assignments {
                identity: identity(flags)?,
                target: targets.into_iter().next(),
                state: nonempty(flags, "state"),
            })
        }
        "cancel-wake" => {
            let wake_id = parsed
                .positional
                .get(1)
                .cloned()
                .ok_or_else(|| "usage: tightbeam cancel-wake <wakeId>".to_owned())?;
            Ok(Command::CancelWake {
                identity: identity(flags)?,
                wake_id,
            })
        }
        "resume-claim" => {
            let usage = "usage: tightbeam resume-claim --session EXACT --seq <positive turnSeq>";
            if parsed.positional.len() != 1 {
                return Err(usage.to_owned());
            }
            let turn_seq = nonempty(flags, "seq")
                .and_then(|value| value.parse::<i64>().ok())
                .filter(|value| *value > 0)
                .ok_or_else(|| usage.to_owned())?;
            Ok(Command::ResumeClaim {
                identity: identity(flags)?,
                session_key: nonempty(flags, "session").ok_or_else(|| usage.to_owned())?,
                turn_seq,
            })
        }
        "settle-turn" => {
            let usage = "usage: tightbeam settle-turn --session <key> --seq <turnSeq> --outcome cancel|fail --reason <text> --key <idempotencyKey>";
            if parsed.positional.len() != 1 {
                return Err(usage.to_owned());
            }

            let outcome = nonempty(flags, "outcome").ok_or_else(|| usage.to_owned())?;
            if !matches!(outcome.as_str(), "cancel" | "fail") {
                return Err("--outcome must be cancel or fail".to_owned());
            }

            let turn_seq = nonempty(flags, "seq").ok_or_else(|| usage.to_owned())?;
            let normalized_turn_seq = turn_seq
                .parse::<i64>()
                .map(|value| value.to_string())
                .map_err(|_| "--seq must be a positive integer".to_owned())?;

            Ok(Command::SettleTurn {
                identity: identity(flags)?,
                session_key: nonempty(flags, "session").ok_or_else(|| usage.to_owned())?,
                turn_seq: normalized_turn_seq,
                outcome,
                reason: nonempty(flags, "reason").ok_or_else(|| usage.to_owned())?,
                idempotency_key: nonempty(flags, "key").ok_or_else(|| usage.to_owned())?,
            })
        }
        "identity" => parse_identity_command(&parsed, flags),
        "subtree-guidance" => parse_subtree_guidance_command(&parsed, flags),
        "kungfu" => match parsed.positional.as_slice() {
            [_, list] if list == "list" => Ok(Command::KungfuList {
                identity: identity(flags)?,
            }),
            [_, setup, bundle] if setup == "setup" => Ok(Command::KungfuSetup {
                identity: identity(flags)?,
                name: bundle.clone(),
            }),
            _ => Err("usage: tightbeam kungfu list | tightbeam kungfu setup <bundle>".to_owned()),
        },
        "sentinel" => parse_sentinel(&parsed, flags),
        "learn" | "unlearn" => {
            if parsed.positional.len() != 2 {
                return Err(if parsed.positional[0] == "learn" {
                    "usage: tightbeam learn <bundle | github-source> [--key <idempotencyKey>]"
                        .to_owned()
                } else {
                    "usage: tightbeam unlearn <bundle> [--key <idempotencyKey>]".to_owned()
                });
            }
            let name = parsed.positional[1].clone();
            let identity = identity(flags)?;
            if parsed.positional[0] == "learn" {
                Ok(Command::Learn {
                    identity,
                    idempotency_key: nonempty(flags, "key").unwrap_or_else(generated_key),
                    name,
                })
            } else {
                Ok(Command::Unlearn {
                    identity,
                    idempotency_key: nonempty(flags, "key").unwrap_or_else(generated_key),
                    name,
                })
            }
        }
        "onboard" => parse_onboard(&parsed, flags),
        "add-user" => {
            let user_id = parsed
                .positional
                .get(1)
                .cloned()
                .ok_or_else(|| "usage: tightbeam add-user <userId> [--admin]".to_owned())?;
            if parsed.positional.len() != 2 {
                return Err("usage: tightbeam add-user <userId> [--admin]".to_owned());
            }
            Ok(Command::AddUser {
                identity: identity(flags)?,
                user_id,
                admin: flags.contains_key("admin"),
            })
        }
        "accounts" => parse_accounts(&parsed),
        "config" => parse_config(&parsed, flags),
        "holder-prod-report" => {
            closed_command_flags("holder-prod-report", flags, &["since", "until"])?;
            if parsed.positional.len() != 1 {
                return Err(
                    "usage: tightbeam holder-prod-report [--since <epochMs>] [--until <epochMs>]"
                        .to_owned(),
                );
            }
            let time = |flag: &str| {
                flags
                    .get(flag)
                    .map(|value| {
                        value
                            .parse::<i64>()
                            .ok()
                            .filter(|ms| *ms >= 0)
                            .ok_or_else(|| format!("--{flag} needs a Unix millisecond timestamp"))
                    })
                    .transpose()
            };
            Ok(Command::HolderProdReport {
                identity: identity(flags)?,
                since: time("since")?,
                until: time("until")?,
            })
        }
        "host-env-set" => parse_host_env_set(&parsed, flags),
        "host-env-list" => parse_host_env_list(&parsed, flags),
        "host-env-unset" => parse_host_env_unset(&parsed, flags),
        "host-toolchain-set" => parse_host_toolchain_set(&parsed, flags),
        "update-clients" => {
            if parsed.positional.len() != 1 {
                return Err("usage: tightbeam update-clients".to_owned());
            }
            Ok(Command::UpdateClients {
                identity: identity(flags)?,
            })
        }
        "assimilate" => {
            let ssh_dest = parsed
                .positional
                .get(1)
                .cloned()
                .ok_or_else(|| "usage: tightbeam assimilate <ssh-dest>".to_owned())?;
            let selected_identity = identity(flags)?;
            let catalog = match supplied_catalog {
                Some(catalog) => catalog.clone(),
                None => crate::harnesses::catalog_for(
                    Some(crate::attempt_diagnostic::command_context::CommandContext::assimilate_catalog()),
                    flags.contains_key("dry-run"),
                )?,
            };
            let harnesses = match nonempty(flags, "harness") {
                Some(value) => value.split(',').map(str::to_owned).collect::<Vec<_>>(),
                None => catalog.satellite_names(),
            };
            for name in &harnesses {
                catalog.validate_satellite(name)?;
            }
            Ok(Command::Assimilate(AssimilateArgs {
                ssh_dest,
                identity: selected_identity,
                name: nonempty(flags, "name"),
                base_dir: nonempty(flags, "base-dir").unwrap_or_else(|| "~/.tightbeam".to_owned()),
                harnesses,
                catalog,
                dry_run: flags.contains_key("dry-run"),
            }))
        }
        described if described_cli_command(described).is_some() => parse_described(
            described_cli_command(described).expect("checked by the guard"),
            parsed,
        ),
        unknown => Err(format!(
            "unknown command: {unknown} — run 'tightbeam help' for usage."
        )),
    }
}

fn capacity_identity(parsed: &Flags, allowed: &[&str]) -> Result<Identity, String> {
    closed_command_flags("capacity", &parsed.flags, allowed)?;
    if parsed.flags.contains_key("as") {
        return Err("capacity reads accept --as-user or --as-process".into());
    }
    if !parsed.duplicates.is_empty() {
        return Err("capacity does not accept repeated options".into());
    }
    for flag in ["account", "as-user", "as-process"] {
        if let Some(value) = parsed.flags.get(flag) {
            if value.trim().is_empty() || value.starts_with("--") {
                return Err(format!("--{flag} requires a value"));
            }
        }
    }
    identity(&parsed.flags)
}

fn parse_capacity(parsed: &Flags) -> Result<Command, String> {
    let flags = &parsed.flags;
    let account = nonempty(flags, "account");
    let args: Vec<_> = parsed.positional[1..].iter().map(String::as_str).collect();
    let (action, allowed): (_, &[_]) = match args.as_slice() {
        [] | ["show"] => (
            CapacityAction::Show {
                account,
                refresh: flags.contains_key("refresh"),
            },
            &["account", "refresh", "json"],
        ),
        ["history"] => (
            CapacityAction::History {
                account: account.ok_or("capacity history requires --account")?,
            },
            &["account", "json"],
        ),
        ["forecast"] => (CapacityAction::Forecast { account }, &["account", "json"]),
        ["health"] => (CapacityAction::Health, &["json"]),
        ["watch"] => (CapacityAction::Watch { account }, &["account", "json"]),
        _ => return Err("usage: tightbeam help capacity".into()),
    };
    Ok(Command::Capacity {
        identity: capacity_identity(parsed, allowed)?,
        action,
        json: flags.contains_key("json"),
    })
}

fn parse_host_env_set(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    let usage = if flags.contains_key("sentinel") {
        "usage: tightbeam host-env-set [--host <host>] --sentinel <sentinel> NAME=VALUE"
    } else {
        "usage: tightbeam host-env-set --host <host> --harness <harness> NAME=VALUE"
    };
    let assignment = parsed
        .positional
        .get(1)
        .filter(|_| parsed.positional.len() == 2)
        .ok_or_else(|| usage.to_owned())?;
    let (name, value) = assignment.split_once('=').ok_or_else(|| usage.to_owned())?;

    if let Some(sentinel) = sentinel_scope(flags)? {
        return Ok(Command::SentinelEnvSet {
            identity: identity(flags)?,
            host: nonempty(flags, "host"),
            sentinel,
            name: name.to_owned(),
            value: value.to_owned(),
        });
    }

    Ok(Command::HostEnvSet {
        identity: identity(flags)?,
        host: nonempty(flags, "host").ok_or_else(|| usage.to_owned())?,
        harness: nonempty(flags, "harness").ok_or_else(|| usage.to_owned())?,
        name: name.to_owned(),
        value: value.to_owned(),
    })
}

fn parse_host_env_list(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    if parsed.positional.len() != 1 {
        return Err(
            "usage: tightbeam host-env-list [--host <host>] [--harness <harness> | --sentinel <sentinel>]"
                .to_owned(),
        );
    }

    if let Some(sentinel) = sentinel_scope(flags)? {
        return Ok(Command::SentinelEnvList {
            identity: identity(flags)?,
            host: nonempty(flags, "host"),
            sentinel,
        });
    }

    Ok(Command::HostEnvList {
        identity: identity(flags)?,
        host: nonempty(flags, "host"),
        harness: nonempty(flags, "harness"),
    })
}

fn parse_host_env_unset(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    let usage = if flags.contains_key("sentinel") {
        "usage: tightbeam host-env-unset [--host <host>] --sentinel <sentinel> NAME"
    } else {
        "usage: tightbeam host-env-unset --host <host> --harness <harness> NAME"
    };
    let name = parsed
        .positional
        .get(1)
        .filter(|_| parsed.positional.len() == 2)
        .ok_or_else(|| usage.to_owned())?;

    if let Some(sentinel) = sentinel_scope(flags)? {
        return Ok(Command::SentinelEnvUnset {
            identity: identity(flags)?,
            host: nonempty(flags, "host"),
            sentinel,
            name: name.clone(),
        });
    }

    Ok(Command::HostEnvUnset {
        identity: identity(flags)?,
        host: nonempty(flags, "host").ok_or_else(|| usage.to_owned())?,
        harness: nonempty(flags, "harness").ok_or_else(|| usage.to_owned())?,
        name: name.clone(),
    })
}

/// `--sentinel` selects a sentinel's settings scope instead of a harness's; the
/// two scopes never mix in one command.
fn sentinel_scope(flags: &FlagValues) -> Result<Option<String>, String> {
    match (nonempty(flags, "sentinel"), nonempty(flags, "harness")) {
        (Some(_), Some(_)) => Err(
            "--sentinel and --harness name different settings scopes; pass one of them".to_owned(),
        ),
        (sentinel, _) => Ok(sentinel),
    }
}

fn parse_sentinel(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    let usage = "usage: tightbeam sentinel enable <sentinel> | disable <sentinel> | list | events | post --event <event> --key <key> --detail <name=value>... | subscribe --event <event> [--where <name=value>...] [--mode once|standing] [--fallback-after <duration>] | demand [--kind-prefix <prefix>] | subscriptions | unsubscribe <id>";
    match parsed.positional.as_slice() {
        [_, list] if list == "list" => Ok(Command::SentinelList {
            identity: identity(flags)?,
        }),
        [_, events] if events == "events" => Ok(Command::SentinelEvents {
            identity: identity(flags)?,
        }),
        [_, post] if post == "post" => {
            let event = nonempty(flags, "event").ok_or_else(|| usage.to_owned())?;
            let key = nonempty(flags, "key").ok_or_else(|| usage.to_owned())?;
            if parsed.duplicates.contains("event") || parsed.duplicates.contains("key") {
                return Err(usage.to_owned());
            }
            Ok(Command::SentinelPost {
                identity: identity(flags)?,
                event,
                key,
                details: parsed.repeated.get("detail").cloned().unwrap_or_default(),
            })
        }
        [_, demand] if demand == "demand" => {
            let prefixes = parsed
                .repeated
                .get("kind-prefix")
                .cloned()
                .unwrap_or_default();
            if prefixes.iter().any(String::is_empty) {
                return Err("--kind-prefix requires a nonempty prefix".to_owned());
            }
            Ok(Command::SentinelDemand {
                identity: identity(flags)?,
                prefixes,
            })
        }
        [_, subscribe] if subscribe == "subscribe" => {
            let event = nonempty(flags, "event").ok_or_else(|| usage.to_owned())?;
            if parsed.duplicates.contains("event") {
                return Err(usage.to_owned());
            }
            let mode = flags
                .get("mode")
                .cloned()
                .unwrap_or_else(|| "standing".to_owned());
            let fallback_ms = flags
                .get("fallback-after")
                .map(|v| parse_duration("fallback-after", v))
                .transpose()?;
            if !["once", "standing"].contains(&mode.as_str())
                || (mode == "standing" && fallback_ms.is_some())
            {
                return Err("mode must be once or standing; fallback requires once".to_owned());
            }
            Ok(Command::SentinelSubscribe {
                mode,
                fallback_ms,
                identity: identity(flags)?,
                event,
                where_values: parsed.repeated.get("where").cloned().unwrap_or_default(),
            })
        }
        [_, subscriptions] if subscriptions == "subscriptions" => {
            Ok(Command::SentinelSubscriptions {
                identity: identity(flags)?,
            })
        }
        [_, unsubscribe, subscription_id] if unsubscribe == "unsubscribe" => {
            Ok(Command::SentinelUnsubscribe {
                identity: identity(flags)?,
                subscription_id: subscription_id.clone(),
            })
        }
        [_, action, name] if action == "enable" => Ok(Command::SentinelEnable {
            identity: identity(flags)?,
            name: name.clone(),
        }),
        [_, action, name] if action == "disable" => Ok(Command::SentinelDisable {
            identity: identity(flags)?,
            name: name.clone(),
        }),
        _ => Err(usage.to_owned()),
    }
}

fn parse_host_toolchain_set(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    let usage = "usage: tightbeam host-toolchain-set --host <host> --dirs '<json-array>'";
    if parsed.positional.len() != 1 {
        return Err(usage.to_owned());
    }

    let encoded = nonempty(flags, "dirs").ok_or_else(|| usage.to_owned())?;
    let dirs = serde_json::from_str::<Vec<String>>(&encoded)
        .map_err(|error| format!("--dirs must be a JSON array of strings: {error}"))?;

    Ok(Command::HostToolchainSet {
        identity: identity(flags)?,
        host: nonempty(flags, "host").ok_or_else(|| usage.to_owned())?,
        dirs,
    })
}

fn parse_tune(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    const USAGE: &str = "usage: tightbeam tune --session <key> (--harness <harness> [--model <model>] [--effort <level>] [--context <variant>] | --model <model> [--effort <level>] [--context <variant>] | --effort <level> | --fast on|off | --host <host> | --account <accountId>|none)";
    const ALLOWED: &[&str] = &[
        "session",
        "account",
        "harness",
        "model",
        "effort",
        "context",
        "fast",
        "host",
        "as",
        "as-user",
        "as-process",
    ];

    if parsed.positional.len() != 1 || flags.keys().any(|name| !ALLOWED.contains(&name.as_str())) {
        return Err(USAGE.to_owned());
    }

    let required = |name: &str| {
        nonempty(flags, name).ok_or_else(|| format!("--{name} requires a non-empty value"))
    };
    let session_key = required("session")?;

    if flags.contains_key("account") {
        let account = required("account")?;
        if flags
            .keys()
            .any(|name| !["session", "account", "as", "as-user", "as-process"].contains(&name.as_str()))
        {
            return Err("--account is mutually exclusive with the other tune settings".to_owned());
        }
        return Ok(Command::Tune {
            identity: identity(flags)?,
            session_key,
            control: TuneControl::Account(account),
        });
    }

    for name in ["harness", "model", "effort", "context", "fast", "host"] {
        if flags.contains_key(name) && nonempty(flags, name).is_none() {
            return Err(format!("--{name} requires a non-empty value"));
        }
    }

    let harness = nonempty(flags, "harness");
    let model = nonempty(flags, "model");
    let effort = nonempty(flags, "effort");
    let context = nonempty(flags, "context");
    let fast = nonempty(flags, "fast");
    let host = nonempty(flags, "host");

    if model.as_deref().is_some_and(has_packed_effort) {
        return Err("--model must not pack an effort; pass --effort separately".to_owned());
    }

    let control = match (harness, model, effort, context, fast, host) {
        (Some(harness), model, effort, context, None, None) => TuneControl::Harness {
            harness,
            model,
            effort,
            context,
        },
        (None, Some(model), effort, context, None, None) => TuneControl::Model {
            model,
            effort,
            context,
        },
        (None, None, Some(effort), None, None, None) => TuneControl::Effort(effort),
        (None, None, None, None, Some(fast), None) if fast == "on" || fast == "off" => {
            TuneControl::Fast(fast)
        }
        (None, None, None, None, Some(_), None) => {
            return Err("--fast must be on or off".to_owned());
        }
        (None, None, None, None, None, Some(host)) => TuneControl::Host(host),
        (None, None, None, Some(_), None, None) => {
            return Err("--context requires --model".to_owned());
        }
        (_, _, _, _, Some(_), _) => {
            return Err(
                "--fast is mutually exclusive with --harness, --model, --effort, --context, and --host"
                    .to_owned(),
            );
        }
        _ => return Err(USAGE.to_owned()),
    };

    Ok(Command::Tune {
        identity: identity(flags)?,
        session_key,
        control,
    })
}

fn has_packed_effort(model: &str) -> bool {
    model
        .rsplit_once('[')
        .and_then(|(_, suffix)| suffix.strip_suffix(']'))
        .is_some_and(|suffix| matches!(suffix, "low" | "medium" | "high" | "xhigh" | "max"))
}

fn parse_harness_process(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    match (
        parsed.positional.get(1).map(String::as_str),
        parsed.positional.get(2),
        parsed.positional.get(3),
    ) {
        (Some("list"), None, None) => Ok(Command::HarnessProcesses {
            identity: identity(flags)?,
        }),
        (Some("settle"), Some(launch_id), None) => Ok(Command::HarnessProcessSettle {
            identity: identity(flags)?,
            launch_id: launch_id.clone(),
            adapter_key: nonempty(flags, "adapter-key")
                .ok_or_else(|| "harness-process settle requires --adapter-key".to_owned())?,
        }),
        _ => Err(
            "usage: tightbeam harness-process list | settle <launch-id> --adapter-key <key>"
                .to_owned(),
        ),
    }
}

fn priority_flag(flags: &FlagValues) -> Result<Option<String>, String> {
    nonempty(flags, "priority")
        .map(|value| {
            if value != "-0" && serde_json::from_str::<serde_json::Number>(&value).is_ok() {
                Ok(value)
            } else {
                Err("priority must be an integer from 0 through 8".to_owned())
            }
        })
        .transpose()
}

fn validate_account_flags(
    verb: &str,
    parsed: &Flags,
    allowed: &[&str],
    read: bool,
) -> Result<Identity, String> {
    closed_command_flags(verb, &parsed.flags, allowed)?;
    if read && parsed.flags.contains_key("as") {
        return Err(format!("{verb} reads accept --as-user or --as-process"));
    }
    if !parsed.duplicates.is_empty() || !parsed.missing_values.is_empty() {
        return Err(format!("{verb} does not accept repeated options or options missing values"));
    }
    for flag in ["as", "as-user", "as-process"] {
        if let Some(value) = parsed.flags.get(flag) {
            if value.trim().is_empty() || value.starts_with("--") {
                return Err(format!("--{flag} requires a value"));
            }
        }
    }
    identity(&parsed.flags)
}

fn parse_accounts(parsed: &Flags) -> Result<Command, String> {
    let args: Vec<_> = parsed.positional[1..].iter().map(String::as_str).collect();
    let action = match args.as_slice() {
        ["list"] => AccountAction::List,
        [verb, account] if !account.trim().is_empty() => {
            let account = (*account).to_owned();
            match *verb {
                "show" => AccountAction::Show(account),
                "use" => AccountAction::Use(account),
                "enable" => AccountAction::Enable(account),
                "disable" => AccountAction::Disable(account),
                "remove" => AccountAction::Remove(account),
                "verify" => AccountAction::Verify(account),
                _ => return Err("usage: tightbeam help accounts".into()),
            }
        }
        ["rename", account, label] if !account.trim().is_empty() && !label.trim().is_empty() => {
            AccountAction::Rename {
                account: (*account).into(),
                label: (*label).into(),
            }
        }
        _ => return Err("usage: tightbeam help accounts".into()),
    };
    let read = matches!(action, AccountAction::List | AccountAction::Show(_));
    let flags: &[&str] = if read { &["json"] } else { &[] };
    Ok(Command::Accounts {
        identity: validate_account_flags("accounts", parsed, flags, read)?,
        action,
        json: parsed.flags.contains_key("json"),
    })
}

fn parse_config(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    let account_switching = parsed
        .positional
        .get(2)
        .is_some_and(|s| s == "account-switching");
    let harness = nonempty(flags, "harness");
    if account_switching
        && (parsed.missing_values.contains("harness")
            || parsed.duplicates.contains("harness")
            || flags.contains_key("harness") && harness.is_none())
    {
        return Err("--harness takes one harness name".to_owned());
    }

    match (
        parsed.positional.get(1).map(String::as_str),
        parsed.positional.get(2).map(String::as_str),
        parsed.positional.get(3),
        parsed.positional.get(4),
    ) {
        (Some("get"), Some(setting @ ("default-archetype" | "default-priority" | "holder-prod-hourly-cap" | "holder-prod-mode" | "holder-prod-quiet-minutes" | "holder-prod-scan-interval-seconds" | "holder-prod-per-scan-cap")), None, None) => Ok(Command::ConfigGet {
            identity: identity(flags)?,
            setting: setting.to_owned(),
            harness: None,
        }),
        (Some("get"), Some("account-switching"), None, None) => Ok(Command::ConfigGet {
            identity: identity(flags)?,
            setting: "account-switching".to_owned(),
            harness,
        }),
        (Some("set"), Some("account-switching"), Some(value), None)
            if matches!(value.as_str(), "on" | "off") => Ok(Command::ConfigSet {
                identity: identity(flags)?,
                setting: "account-switching".to_owned(),
                value: value.clone(),
                harness,
        }),
        (Some("set"), Some(setting @ ("default-archetype" | "holder-prod-mode")), Some(value), None) => Ok(Command::ConfigSet {
            identity: identity(flags)?,
            setting: setting.to_owned(),
            value: value.clone(),
            harness: None,
        }),
        (Some("set"), Some("default-priority"), Some(value), None) => {
            if value == "-0" || serde_json::from_str::<serde_json::Number>(value).is_err() {
                return Err("default-priority must be an integer from 0 through 8".to_owned());
            }
            Ok(Command::ConfigSet {
                identity: identity(flags)?,
                setting: "default-priority".to_owned(),
                value: value.clone(),
                harness: None,
            })
        }
        (Some("set"), Some(setting @ ("holder-prod-hourly-cap" | "holder-prod-quiet-minutes" | "holder-prod-scan-interval-seconds" | "holder-prod-per-scan-cap")), Some(value), None) => {
            let number = value
                .parse::<u64>()
                .ok()
                .filter(|number| *number > 0 && (setting != "holder-prod-quiet-minutes" || *number <= 525_600))
                .ok_or_else(|| {
                    if setting == "holder-prod-quiet-minutes" {
                        "holder-prod-quiet-minutes must be an integer from 1 through 525600".to_owned()
                    } else {
                        format!("{setting} must be a positive integer")
                    }
                })?;
            Ok(Command::ConfigSet {
                identity: identity(flags)?,
                setting: setting.to_owned(),
                value: number.to_string(),
                harness: None,
            })
        }
        _ => Err(
            "usage: tightbeam config get <setting> | config set <setting> <value>. See tightbeam --help for setting names and values."
                .to_owned(),
        ),
    }
}

fn parse_identity_command(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    match parsed.positional.get(1).map(String::as_str) {
        Some("current") if parsed.positional.len() == 2 && flags.is_empty() => {
            Ok(Command::IdentityCurrent)
        }
        Some("edit") => {
            const USAGE: &str = "usage: tightbeam identity edit <archetype> [--manifest | --skill <name> [--rm]] [--file <path>] [--key <idempotencyKey>] | tightbeam identity edit --guidance <name> [--file <path>] [--key <idempotencyKey>] | tightbeam identity edit --operating-manual [--file <path>] [--key <idempotencyKey>]";
            let operating_manual = flags.contains_key("operating-manual");
            let guidance = nonempty(flags, "guidance");
            let shared_guidance = operating_manual || guidance.is_some();
            let archetype = parsed.positional.get(2).cloned();
            if parsed.positional.len() != if shared_guidance { 2 } else { 3 } {
                return Err(USAGE.to_owned());
            }
            let manifest = flags.contains_key("manifest");
            let skill = nonempty(flags, "skill");
            let remove = flags.contains_key("rm");
            if operating_manual && guidance.is_some() {
                return Err("--operating-manual and --guidance are mutually exclusive".to_owned());
            }
            if shared_guidance && (manifest || skill.is_some() || remove) {
                return Err("shared guidance edits take no --manifest, --skill or --rm".to_owned());
            }
            if manifest && skill.is_some() {
                return Err("--manifest and --skill are mutually exclusive".to_owned());
            }
            if remove && skill.is_none() {
                return Err("--rm requires --skill <name>".to_owned());
            }
            if remove && flags.contains_key("file") {
                return Err("--file is not valid with --rm".to_owned());
            }
            let content = if remove {
                None
            } else {
                Some(match nonempty(flags, "file") {
                    Some(path) => fs::read(path)
                        .map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
                        .map_err(|error| error.to_string())?,
                    None => {
                        use std::io::Read;
                        let mut content = String::new();
                        std::io::stdin()
                            .read_to_string(&mut content)
                            .map_err(|error| error.to_string())?;
                        content
                    }
                })
            };
            Ok(Command::IdentityEdit {
                identity: identity(flags)?,
                idempotency_key: nonempty(flags, "key").unwrap_or_else(generated_key),
                archetype,
                manifest,
                operating_manual,
                guidance,
                skill,
                remove,
                content,
            })
        }
        Some("status") if parsed.positional.len() <= 3 => Ok(Command::IdentityStatus {
            identity: identity(flags)?,
            archetype: parsed.positional.get(2).cloned(),
        }),
        Some("relearn") if parsed.positional.len() <= 3 => {
            let actions = ["abort", "resolve"]
                .into_iter()
                .filter(|name| flags.contains_key(*name))
                .collect::<Vec<_>>();
            if actions.len() > 1 {
                return Err("--abort and --resolve are mutually exclusive".to_owned());
            }
            let source = parsed.positional.get(2).cloned();
            if source.is_some() && !actions.is_empty() {
                return Err(
                    "usage: tightbeam identity relearn [<github-source> | --abort | --resolve] [--key <idempotencyKey>]"
                        .to_owned(),
                );
            }
            Ok(Command::IdentityRelearn {
                identity: identity(flags)?,
                idempotency_key: nonempty(flags, "key").unwrap_or_else(generated_key),
                action: actions.first().map(|value| (*value).to_owned()),
                source,
            })
        }
        Some("repoint") if parsed.positional.len() == 4 => Ok(Command::IdentityRepoint {
            identity: identity(flags)?,
            session_key: parsed.positional[2].clone(),
            archetype: parsed.positional[3].clone(),
        }),
        Some("apply") => {
            let session_key = parsed.positional.get(2).cloned();
            let all = flags.contains_key("all");
            if parsed.positional.len() > 3 || all == session_key.is_some() {
                return Err("usage: tightbeam identity apply (<session> | --all)".to_owned());
            }
            Ok(Command::IdentityApply {
                identity: identity(flags)?,
                session_key,
                all,
            })
        }
        _ => Err(
            "usage: tightbeam identity current|edit|status|relearn|repoint|apply ...".to_owned(),
        ),
    }
}

fn parse_subtree_guidance_command(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    match parsed.positional.get(1).map(String::as_str) {
        Some("set") if parsed.positional.len() == 3 => {
            let name = parsed.positional[2].clone();
            let archetypes = nonempty(flags, "archetype").map(|value| {
                value
                    .split(',')
                    .map(str::trim)
                    .filter(|name| !name.is_empty())
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            });
            let text = match nonempty(flags, "file") {
                Some(path) => fs::read(path)
                    .map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
                    .map_err(|error| error.to_string())?,
                None => {
                    use std::io::Read;
                    let mut text = String::new();
                    std::io::stdin()
                        .read_to_string(&mut text)
                        .map_err(|error| error.to_string())?;
                    text
                }
            };
            Ok(Command::SubtreeGuidanceSet {
                identity: identity(flags)?,
                name,
                archetypes,
                text,
            })
        }
        Some("withdraw") if parsed.positional.len() == 3 => Ok(Command::SubtreeGuidanceWithdraw {
            identity: identity(flags)?,
            name: parsed.positional[2].clone(),
        }),
        Some("show") if parsed.positional.len() == 2 => Ok(Command::SubtreeGuidanceShow {
            identity: identity(flags)?,
            session_key: nonempty(flags, "session"),
        }),
        _ => Err(
            "usage: tightbeam subtree-guidance set <name> [--archetype <a,b>] [--file <path>] | \
             tightbeam subtree-guidance withdraw <name> | \
             tightbeam subtree-guidance show [--session <key>]"
                .to_owned(),
        ),
    }
}

fn parse_onboard(parsed: &Flags, flags: &FlagValues) -> Result<Command, String> {
    if parsed.positional.len() != 2 {
        return Err(
            "usage: tightbeam onboard <provider> [--endpoint URL] [--api-key | --daemon-credential] [--hostname HOST]"
                .to_owned(),
        );
    }
    let provider = parsed.positional[1].clone();
    let github = provider == "github";
    let ceremony = crate::ceremonies::onboarding(&provider);
    if !github && ceremony.is_none() {
        return Err(format!("no supported onboarding ceremony for {provider}"));
    }
    let named_endpoint = ceremony == Some(Onboarding::NamedOpenAiEndpoint);
    let opencode_key = ceremony == Some(Onboarding::OpenCodeGoKey);
    let allowed = [
        "api-key",
        "owner",
        "daemon-credential",
        "endpoint",
        "name",
        "hostname",
        "remote",
        "account",
        "label",
        "as",
        "as-user",
        "as-process",
    ];
    if flags.keys().any(|flag| !allowed.contains(&flag.as_str())) {
        return Err(
            "usage: tightbeam onboard <provider> [--endpoint URL] [--api-key | --daemon-credential] [--hostname HOST]"
                .to_owned(),
        );
    }
    let endpoint = nonempty(flags, "endpoint");
    let provider_name = nonempty(flags, "name");
    let hostname = nonempty(flags, "hostname");
    let remote = nonempty(flags, "remote");
    let daemon_credential = flags.contains_key("daemon-credential");
    if daemon_credential && flags.contains_key("api-key") {
        return Err("--daemon-credential and --api-key are mutually exclusive".to_owned());
    }
    if daemon_credential && !opencode_key {
        return Err(
            "--daemon-credential is only valid for tightbeam onboard opencode-go".to_owned(),
        );
    }
    if github && flags.contains_key("api-key") {
        return Err(
            "tightbeam onboard github does not accept --api-key; use GitHub CLI browser/device auth"
                .to_owned(),
        );
    }
    if opencode_key
        && !flags.contains_key("api-key")
        && !daemon_credential
        && !flags.contains_key("account")
    {
        return Err(
            "tightbeam onboard opencode-go requires --api-key, --daemon-credential or --account; OpenCode Go has no subscription onboarding path"
                .to_owned(),
        );
    }
    if named_endpoint {
        if endpoint.is_none() {
            return Err("tightbeam onboard local-openai requires --endpoint URL".to_owned());
        }
        if provider_name.is_none() {
            return Err("tightbeam onboard local-openai requires --name NAME".to_owned());
        }
        if hostname.is_some() || remote.is_some() {
            return Err(
                "tightbeam onboard local-openai does not accept --hostname or --remote".to_owned(),
            );
        }
    } else if endpoint.is_some() {
        return Err("--endpoint is only valid for tightbeam onboard local-openai".to_owned());
    }
    if !named_endpoint && provider_name.is_some() {
        return Err("--name is only valid for tightbeam onboard local-openai".to_owned());
    }
    if github
        && ["as", "as-user", "as-process"]
            .iter()
            .any(|flag| flags.contains_key(*flag))
    {
        return Err(
            "tightbeam onboard github is host-local and does not accept identity flags".to_owned(),
        );
    }
    if !github && hostname.is_some() {
        return Err("--hostname is only valid for tightbeam onboard github".to_owned());
    }
    if !github && remote.is_some() {
        return Err("--remote is only valid for tightbeam onboard github".to_owned());
    }
    // Cursor authenticates ONLY with an API key -- its `login` writes the OS
    // login keychain, which a headless worker cannot reach, so there is no
    // subscription ceremony to fall back to. Requiring --api-key here fails
    // loudly at parse time rather than routing an empty request into the
    // subscription path, which has no cursor branch and would die deeper with a
    // worse message.
    if ceremony == Some(Onboarding::CursorApiKey) && !flags.contains_key("api-key") {
        return Err(
            "tightbeam onboard cursor requires --api-key; Cursor has no subscription login"
                .to_owned(),
        );
    }
    let account = nonempty(flags, "account");
    let label = nonempty(flags, "label");
    if (flags.contains_key("account") && account.is_none())
        || (flags.contains_key("label") && label.is_none())
    {
        return Err("--account and --label require nonempty values".to_owned());
    }
    if account.is_some() || label.is_some() {
        // Every harness signs accounts in through its own adapter; the gateway
        // names the sign-in step, so --api-key has no meaning here.
        if flags.contains_key("api-key") || daemon_credential {
            return Err(
                "--account signs in through the harness's own sign-in; omit --api-key".to_owned(),
            );
        }
        match account.as_deref() {
            Some("new")
                if label
                    .as_ref()
                    .is_some_and(|name| !name.trim().is_empty() && name.chars().count() <= 80) => {}
            Some("new") => {
                return Err("--account new requires --label with 1–80 characters".to_owned());
            }
            Some(id) if id.starts_with("acct_") && label.is_none() => {}
            _ => return Err("use --account new --label LABEL or --account ACCOUNT_ID".to_owned()),
        }
    }
    Ok(Command::Onboard {
        identity: identity(flags)?,
        owner_user_id: nonempty(flags, "owner"),
        provider,
        api_key: flags.contains_key("api-key"),
        daemon_credential,
        endpoint,
        provider_name,
        hostname,
        remote,
        account,
        label,
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn harklight_capture_requires_one_stdin_object() {
        let catalog = crate::harnesses::catalog().unwrap();
        let argv = strings(&["harklight-capture", "--session", "origin"]);
        for input in ["", "null", "[]", "{} {}", "{} trailing"] {
            assert!(parse_with_input(argv.clone(), &catalog, &mut input.as_bytes()).is_err());
        }
        let parsed = parse_with_input(argv, &catalog, &mut b" {}\n".as_slice()).unwrap();
        assert!(matches!(parsed, Command::HarklightCapture { session, .. } if session == "origin"));
    }

    #[test]
    fn accounts_distinguishes_rest_reads_from_mutations() {
        assert!(matches!(
            parse(strings(&["accounts", "show", "acct_test", "--json", "--as-user", "operator"])),
            Ok(Command::Accounts {
                action: AccountAction::Show(id),
                identity: Identity::User(user),
                json: true,
            }) if id == "acct_test" && user == "operator"
        ));
        assert!(matches!(
            parse(strings(&["accounts", "rename", "acct_test", "Second login"])),
            Ok(Command::Accounts {
                action: AccountAction::Rename { account, label },
                ..
            }) if account == "acct_test" && label == "Second login"
        ));
        assert!(parse(strings(&["accounts", "enable", "acct_test", "--json"])).is_err());
        assert!(parse(strings(&["accounts", "list", "--as", "reader"])).is_err());
    }

    #[test]
    fn item_wait_accepts_record_fallbacks() {
        for target in ["--assignment", "--decision"] {
            assert!(
                parse(strings(&[
                    "work-item-wait",
                    "wi_1",
                    target,
                    "target_1",
                    "--fallback-after",
                    "3h",
                    "--wait-reason",
                    "Waiting for target"
                ]))
                .is_ok()
            );
        }
    }

    #[test]
    fn onboard_account_options_require_an_explicit_selection() {
        assert!(matches!(
            parse(strings(&["onboard", "openai", "--account", "new", "--label", "Second"])),
            Ok(Command::Onboard { account: Some(account), label: Some(label), .. })
                if account == "new" && label == "Second"
        ));
        assert!(
            parse(strings(&[
                "onboard",
                "anthropic",
                "--account",
                "acct_fixture"
            ]))
            .is_ok()
        );
        for command in [
            &["onboard", "openai", "--account", "new"][..],
            &["onboard", "openai", "--label", "Second"],
            &[
                "onboard",
                "anthropic",
                "--account",
                "acct_fixture",
                "--label",
                "Rename",
            ],
            &[
                "onboard",
                "openai",
                "--api-key",
                "--account",
                "acct_fixture",
            ],
        ] {
            assert!(parse(strings(command)).is_err(), "{command:?}");
        }
        for provider in ["opencode-go", "antigravity"] {
            assert!(
                parse(strings(&["onboard", provider, "--account", "new", "--label", "Second"]))
                    .is_ok(),
                "{provider}"
            );
        }
    }

    #[test]
    fn progress_inputs_preserve_values_and_refuse_conflicts() {
        for percent in ["0", "100"] {
            assert!(
                matches!(parse(strings(&["harklight-progress", "--message", "m", "--percent", percent,
                "--stage", " arbitrary stage ", "--note", " exact\n "])),
                Ok(Command::HarklightProgress { stage: Some(stage), note: Some(note), .. })
                if stage == " arbitrary stage " && note == " exact\n ")
            );
            assert!(
                matches!(parse(strings(&["harklight-send", "--session", "new", "--sender-id", "s",
                "--title", "t", "--progress", percent, "--progress-stage", "custom"])),
                Ok(Command::HarklightSend { message_type, .. }) if message_type == "progress")
            );
        }
        for percent in ["101", "-1", "1.5", ""] {
            assert!(
                parse(strings(&[
                    "harklight-progress",
                    "--message",
                    "m",
                    "--percent",
                    percent,
                    "--stage",
                    "s"
                ]))
                .is_err()
            );
        }
        assert!(
            parse(strings(&[
                "harklight-progress",
                "--message",
                "m",
                "--percent",
                "0",
                "--stage",
                " "
            ]))
            .is_err()
        );
    }

    #[test]
    fn next_update_due_is_passed_as_given_on_progress_send_and_update() {
        for when in ["2026-12-10T09:33:20Z", "45m", "6h", "2d"] {
            assert!(matches!(
                parse(strings(&["harklight-progress", "--message", "m", "--percent", "40",
                    "--stage", "Index", "--next-update-due", when])),
                Ok(Command::HarklightProgress { next_update_due: Some(due), .. }) if due == when
            ));
            assert!(matches!(
                parse(strings(&["harklight-send", "--session", "new", "--sender-id", "s",
                    "--title", "t", "--type", "progress", "--progress", "10",
                    "--progress-stage", "Build", "--next-update-due", when])),
                Ok(Command::HarklightSend { next_update_due: Some(due), .. }) if due == when
            ));
        }
        assert!(matches!(
            parse(strings(&[
                "harklight-progress",
                "--message",
                "m",
                "--percent",
                "40",
                "--stage",
                "Index"
            ])),
            Ok(Command::HarklightProgress {
                progress_plan_json: None,
                blocked: None,
                next_update_due: None,
                ..
            })
        ));
    }

    #[test]
    fn progress_send_keeps_independent_input_errors() {
        let base = [
            "harklight-send",
            "--session",
            "new",
            "--sender-id",
            "s",
            "--title",
            "title",
        ];
        for (extra, expected) in [
            (
                vec!["--progress", "101", "--progress-stage", "Review"],
                "--progress must be an integer from 0 to 100",
            ),
            (
                vec!["--progress", "42"],
                "--progress-stage requires a nonblank label",
            ),
            (
                vec!["--progress", "42", "--progress-stage", " "],
                "--progress-stage requires a nonblank label",
            ),
            (
                vec!["--progress-note", "review"],
                "--progress-stage and --progress-note require --progress",
            ),
            (
                vec!["--type", "progress"],
                "--type progress requires --progress and --progress-stage",
            ),
        ] {
            let mut args = base.to_vec();
            args.extend(extra);
            assert_eq!(parse(strings(&args)).unwrap_err(), expected);
        }
    }

    #[test]
    fn progress_with_reply_preserves_the_requested_type() {
        for (extra, expected_type) in [
            (vec![], "progress"),
            (vec!["--type", "progress"], "progress"),
            (vec!["--type", "fyi"], "fyi"),
        ] {
            let mut args = vec![
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "s",
                "--title",
                "t",
                "--progress",
                "42",
                "--progress-stage",
                "Review",
                "--reply",
            ];
            args.extend(extra);
            assert!(matches!(
                parse(strings(&args)),
                Ok(Command::HarklightSend {
                    message_type,
                    reply: true,
                    progress: Some(42),
                    ..
                }) if message_type == expected_type
            ));
        }
    }

    #[test]
    fn revoke_requires_exactly_one_reason_before_dispatch() {
        for args in [
            strings(&["revoke-assignment", "asg_test"]),
            strings(&["revoke-assignment", "asg_test", "--reason", ""]),
            strings(&[
                "revoke-assignment",
                "asg_test",
                "--reason",
                "one",
                "--reason",
                "two",
            ]),
        ] {
            assert!(parse(args).is_err());
        }
        assert!(matches!(
            parse(strings(&["revoke-assignment", "asg_test", "--reason", "superseded"])),
            Ok(Command::RevokeAssignment { assignment_id, reason, .. })
                if assignment_id == "asg_test" && reason == "superseded"
        ));
    }

    #[test]
    fn assignment_stop_turn_requires_one_reason_and_only_identity_overrides() {
        for args in [
            strings(&["assignment-stop-turn", "asg_test"]),
            strings(&["assignment-stop-turn", "asg_test", "--reason", ""]),
            strings(&[
                "assignment-stop-turn",
                "asg_test",
                "--reason",
                "one",
                "--reason",
                "two",
            ]),
            strings(&[
                "assignment-stop-turn",
                "asg_test",
                "--reason",
                "stop",
                "--session",
                "holder",
            ]),
        ] {
            assert!(parse(args).is_err());
        }

        assert!(matches!(
            parse(strings(&[
                "assignment-stop-turn",
                "asg_test",
                "--reason",
                "replace the stale turn",
                "--as-user",
                "nora",
            ])),
            Ok(Command::AssignmentStopTurn {
                identity: Identity::User(user_id),
                assignment_id,
                reason,
            }) if user_id == "nora"
                && assignment_id == "asg_test"
                && reason == "replace the stale turn"
        ));
    }

    #[test]
    fn cancel_turn_requires_a_target_and_accepts_ordinary_identities() {
        for args in [
            strings(&["cancel-turn"]),
            strings(&["cancel-turn", "--as-user", "owner"]),
            strings(&[
                "cancel-turn",
                "--session",
                "s1",
                "--as-user",
                "owner",
                "--reason",
                "extra",
            ]),
        ] {
            assert!(parse(args).is_err());
        }

        assert_eq!(
            parse(strings(&["cancel-turn", "--session", "s1"])),
            Ok(Command::CancelTurn {
                identity: Identity::Session,
                session_key: "s1".to_owned()
            })
        );
        for suffix in [vec!["--as", "worker"], vec!["--as-process", "automation"]] {
            let mut argv = vec!["cancel-turn", "--session", "s1"];
            argv.extend(suffix);
            assert!(parse(strings(&argv)).is_ok());
        }

        assert_eq!(
            parse(strings(&[
                "cancel-turn",
                "--session",
                "agent:worker s_123",
                "--as-user",
                "owner",
            ])),
            Ok(Command::CancelTurn {
                identity: Identity::User("owner".to_owned()),
                session_key: "agent:worker s_123".to_owned(),
            })
        );
    }

    #[test]
    fn identity_current_rejects_other_session_overrides() {
        assert_eq!(
            super::parse(vec!["identity".into(), "current".into()]),
            Ok(super::Command::IdentityCurrent)
        );
        for suffix in [
            vec!["--as", "other"],
            vec!["--as-user", "other"],
            vec!["--as-process", "other"],
            vec!["other-session"],
        ] {
            let mut args = vec!["identity".to_owned(), "current".to_owned()];
            args.extend(suffix.into_iter().map(str::to_owned));
            assert!(super::parse(args).is_err());
        }
    }

    use super::*;

    fn strings(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).to_owned()).collect()
    }

    #[test]
    fn send_command_uses_session_identity_and_closed_inputs() {
        assert_eq!(
            parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
                "--type",
                "request",
                "--kind",
                "blocker",
                "--importance",
                "high",
                "--stake",
                "the demo slips",
                "--by-when",
                "2026-11-01T17:00:00Z",
                "--reply",
                "--choices-json",
                r#"["Yes","No"]"#,
                "--files-json",
                r#"["/tmp/request.txt"]"#,
            ])),
            Ok(Command::HarklightSend {
                identity: Identity::Session,
                session: "new".to_owned(),
                sender_id: "sender".to_owned(),
                display_name: None,
                title: "Question".to_owned(),
                message_type: "request".to_owned(),
                message_kind: Some("blocker".to_owned()),
                importance: Some("high".to_owned()),
                ask: None,
                stake: Some("the demo slips".to_owned()),
                by_when: Some("2026-11-01T17:00:00Z".to_owned()),
                thread: None,
                reply: true,
                body: None,
                choices: vec!["Yes".to_owned(), "No".to_owned()],
                choice_groups: None,
                files: vec!["/tmp/request.txt".to_owned()],
                answer_ui: None,
                vendor_session_id: None,
                supersedes: vec![],
                decision_request_id: None,
                filing_wake_id: None,
                progress: None,
                progress_stage: None,
                progress_note: None,
                progress_plan_json: None,
                blocked: None,
                next_update_due: None,
                account: None,
                mementos: None,
            })
        );

        assert!(matches!(
            parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
                "--type",
                "fyi",
                "--account",
                "hosted",
            ])),
            Ok(Command::HarklightSend { account: Some(account), .. }) if account == "hosted"
        ));

        assert!(matches!(
            parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
                "--type",
                "request",
                "--reply",
                "--decision-request-id",
                "dr_12345678-1234-4234-8234-123456789abc",
            ])),
            Ok(Command::HarklightSend {
                decision_request_id: Some(id),
                ..
            }) if id == "dr_12345678-1234-4234-8234-123456789abc"
        ));

        assert!(
            parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
                "--type",
                "request",
                "--reply",
                "--decision-request-id",
                "not-an-id",
            ]))
            .is_err()
        );

        assert!(matches!(parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
                "--type",
                "request",
                "--reply",
                "--as-user",
                "owner",
            ])), Ok(Command::HarklightSend { identity: Identity::User(user), .. }) if user == "owner"));
        assert!(matches!(
            parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
                "--type",
                "request",
                "--reply",
                "--as-process",
                "worker",
            ])),
            Ok(Command::HarklightSend { identity: Identity::Process(process), .. })
                if process == "worker"
        ));
        assert!(
            parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
                "--session-key",
                "someone-else",
            ]))
            .is_err()
        );

        assert_eq!(
            parse(strings(&[
                "harklight-send",
                "--session",
                "new",
                "--sender-id",
                "sender",
                "--title",
                "Question",
            ])),
            Err("--type is required: use --type fyi for a message the person can acknowledge or --type request for choices or a reply".to_owned())
        );
    }

    #[test]
    fn answer_ui_refusals_name_the_local_fix() {
        let base = [
            "harklight-send",
            "--session",
            "new",
            "--sender-id",
            "sender",
            "--title",
            "Choose a cover",
        ];

        let missing_type = [base.as_slice(), &["--answer-ui", "cover.json"]].concat();
        assert_eq!(
            parse(strings(&missing_type)),
            Err(
                "--answer-ui requires --type request; add --type request or remove --answer-ui"
                    .to_owned()
            )
        );

        let wrong_type = [
            base.as_slice(),
            &["--type", "fyi", "--answer-ui", "cover.json"],
        ]
        .concat();
        assert_eq!(
            parse(strings(&wrong_type)),
            Err(
                "--answer-ui requires --type request; add --type request or remove --answer-ui"
                    .to_owned()
            )
        );

        let reply_conflict = [
            base.as_slice(),
            &["--type", "request", "--answer-ui", "cover.json", "--reply"],
        ]
        .concat();
        assert_eq!(
            parse(strings(&reply_conflict)),
            Err("--answer-ui carries its own inputs: remove --reply, or drop --answer-ui and use --choices-json/--reply".to_owned())
        );

        let empty_choices_conflict = [
            base.as_slice(),
            &[
                "--type",
                "request",
                "--answer-ui",
                "cover.json",
                "--choices-json",
                "[]",
            ],
        ]
        .concat();
        assert_eq!(
            parse(strings(&empty_choices_conflict)),
            Err("--answer-ui carries its own inputs: remove --choices-json, or drop --answer-ui and use --choices-json/--reply".to_owned())
        );

        for (args, error) in [
            (
                &reply_conflict,
                "--answer-ui carries its own inputs: remove --reply, or drop --answer-ui and use --choices-json/--reply",
            ),
            (
                &empty_choices_conflict,
                "--answer-ui carries its own inputs: remove --choices-json, or drop --answer-ui and use --choices-json/--reply",
            ),
        ] {
            let with_progress = [
                args.as_slice(),
                &["--progress", "42", "--progress-stage", "Review"],
            ]
            .concat();
            assert_eq!(parse(strings(&with_progress)).unwrap_err(), error);
        }

        let empty_path = [base.as_slice(), &["--type", "request", "--answer-ui", ""]].concat();
        assert_eq!(
            parse(strings(&empty_path)),
            Err(
                "--answer-ui requires a non-empty path; provide a path or remove --answer-ui"
                    .to_owned()
            )
        );
    }

    #[test]
    fn harklight_agent_actions_require_their_scoped_inputs() {
        assert_eq!(
            parse(strings(&["harklight-read", "--handle", "handle-example"])),
            Ok(Command::HarklightRead {
                identity: Identity::Session,
                handle: "handle-example".to_owned(),
            })
        );
        assert_eq!(
            parse(strings(&[
                "harklight-ack",
                "--handle",
                "handle-example",
                "--event",
                "event-1",
            ])),
            Ok(Command::HarklightAck {
                identity: Identity::Session,
                handle: "handle-example".to_owned(),
                event: "event-1".to_owned(),
            })
        );
        assert_eq!(
            parse(strings(&[
                "harklight-reply",
                "--handle",
                "handle-example",
                "--request",
                "request-1",
                "--in-reply-to",
                "event-1",
                "--body",
                "Details",
                "--op-id",
                "op-1",
            ])),
            Ok(Command::HarklightReply {
                identity: Identity::Session,
                handle: "handle-example".to_owned(),
                request: "request-1".to_owned(),
                in_reply_to: "event-1".to_owned(),
                body: "Details".to_owned(),
                op_id: Some("op-1".to_owned()),
            })
        );
        assert_eq!(
            parse(strings(&[
                "harklight-result",
                "--handle",
                "handle-example",
                "--request",
                "request-1",
                "--in-reply-to",
                "event-1",
                "--status",
                "received",
            ])),
            Ok(Command::HarklightResult {
                identity: Identity::Session,
                handle: "handle-example".to_owned(),
                request: "request-1".to_owned(),
                in_reply_to: "event-1".to_owned(),
                status: "received".to_owned(),
                op_id: None,
            })
        );

        assert!(parse(strings(&["harklight-ack", "--handle", "handle-example"])).is_err());
        assert!(
            parse(strings(&[
                "harklight-result",
                "--handle",
                "handle-example",
                "--request",
                "request-1",
                "--in-reply-to",
                "event-1",
                "--status",
                "unknown",
            ]))
            .is_err()
        );
    }

    #[test]
    fn harklight_follow_requires_exactly_one_selector() {
        assert_eq!(
            parse(strings(&[
                "harklight-follow",
                "--message",
                "message-example"
            ])),
            Ok(Command::HarklightFollow {
                identity: Identity::Session,
                message: Some("message-example".to_owned()),
                handle: None,
                account: None,
            })
        );
        assert_eq!(
            parse(strings(&["harklight-follow", "--handle", "handle-example"])),
            Ok(Command::HarklightFollow {
                identity: Identity::Session,
                message: None,
                handle: Some("handle-example".to_owned()),
                account: None,
            })
        );
        assert!(parse(strings(&["harklight-follow"])).is_err());
        assert!(
            parse(strings(&[
                "harklight-follow",
                "--message",
                "message-example",
                "--handle",
                "handle-example",
            ]))
            .is_err()
        );
    }

    #[test]
    fn harklight_retry_requires_exactly_one_selector() {
        assert_eq!(
            parse(strings(&["harklight-retry", "--all"])),
            Ok(Command::HarklightRetry {
                identity: Identity::Session,
                all: true,
                message: None,
                handle: None,
                account: None,
            })
        );
        assert_eq!(
            parse(strings(&[
                "harklight-retry",
                "--message",
                "message-example"
            ])),
            Ok(Command::HarklightRetry {
                identity: Identity::Session,
                all: false,
                message: Some("message-example".to_owned()),
                handle: None,
                account: None,
            })
        );
        assert_eq!(
            parse(strings(&["harklight-retry", "--session", "handle-example"])),
            Ok(Command::HarklightRetry {
                identity: Identity::Session,
                all: false,
                message: None,
                handle: Some("handle-example".to_owned()),
                account: None,
            })
        );

        for args in [
            vec!["harklight-retry"],
            vec!["harklight-retry", "--all", "--session", "handle-example"],
            vec!["harklight-retry", "unexpected", "--all"],
            vec![
                "harklight-retry",
                "--message",
                "message-example",
                "--session",
                "handle-example",
            ],
            vec!["harklight-retry", "--unknown"],
        ] {
            assert!(parse(strings(&args)).is_err(), "accepted {args:?}");
        }
    }

    #[test]
    fn harness_health_review_other_requires_nonblank_cause_and_sends_it() {
        for outcome in ["confirmed_other", "reclassified", "promotion_required"] {
            let required = [
                "harness-health-review-other",
                "hh_example",
                "--outcome",
                outcome,
                "--key",
                "review-1",
            ];
            for cause in [None, Some(""), Some(" \t ")] {
                let mut args = required.to_vec();
                if let Some(cause) = cause {
                    args.extend(["--cause", cause]);
                }
                let error = parse(strings(&args)).unwrap_err();
                assert!(error.contains("--cause"), "{error}");
            }

            let mut args = required.to_vec();
            args.extend(["--cause", "  review judgment  "]);
            let command = parse(strings(&args)).unwrap();
            assert!(matches!(
                &command,
                Command::HarnessHealthReviewOther { cause, .. } if cause == "  review judgment  "
            ));
            let request = crate::dispatch::build_request(&command).unwrap();
            assert_eq!(request.path, "/agent/dispatch");
            let body: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
            assert_eq!(body["verb"], "harness-health-review-other");
            assert_eq!(body["params"]["outcome"], outcome);
            assert_eq!(body["params"]["cause"], "  review judgment  ");
            assert_eq!(body["params"]["idempotencyKey"], "review-1");
            assert_eq!(
                crate::dispatch::build_request(&command).unwrap().body_json,
                request.body_json
            );
        }

        for help in [
            render_help(None),
            render_command_help(None, "harness-health-review-other").unwrap(),
        ] {
            assert!(help.contains(
                "--outcome confirmed_other|reclassified|promotion_required [--named-class <class>]"
            ));
            assert!(help.contains("--cause <text> --key <idempotencyKey>"));
            assert!(help.contains("nonblank reason"));
        }
    }

    #[test]
    fn successor_assignment_input_parses_and_missing_values_refuse_locally() {
        assert!(matches!(
            parse(strings(&[
                "assign",
                "--subject",
                "work",
                "--session",
                "child",
                "--succeeds",
                "asg_full",
            ])),
            Ok(Command::Assign {
                succeeds: Some(value),
                ..
            }) if value == "asg_full"
        ));

        assert!(matches!(
            parse(strings(&[
                "dispatch",
                "--subject",
                "work",
                "--brief",
                "continue it",
                "--to",
                "child",
                "--succeeds",
                "asg_full",
            ])),
            Ok(Command::Dispatch {
                succeeds: Some(value),
                ..
            }) if value == "asg_full"
        ));

        assert_eq!(
            parse(strings(&[
                "assign",
                "--subject",
                "work",
                "--session",
                "child",
                "--succeeds",
            ])),
            Err("--succeeds requires a non-empty assignment id".to_owned())
        );
    }

    #[test]
    fn sentinel_scope_parses_without_a_host_and_excludes_harness() {
        assert_eq!(
            parse(strings(&[
                "host-env-set",
                "--sentinel",
                "example-bundle/watch",
                "EXAMPLE_SETTING=a=b",
                "--as-user",
                "sample-user",
            ])),
            Ok(Command::SentinelEnvSet {
                identity: Identity::User("sample-user".to_owned()),
                host: None,
                sentinel: "example-bundle/watch".to_owned(),
                name: "EXAMPLE_SETTING".to_owned(),
                value: "a=b".to_owned(),
            })
        );
        assert_eq!(
            parse(strings(&[
                "host-env-list",
                "--host",
                "example-host",
                "--sentinel",
                "watch",
            ])),
            Ok(Command::SentinelEnvList {
                identity: Identity::Session,
                host: Some("example-host".to_owned()),
                sentinel: "watch".to_owned(),
            })
        );
        assert_eq!(
            parse(strings(&[
                "host-env-unset",
                "--sentinel",
                "example-bundle/watch",
                "EXAMPLE_SETTING",
            ])),
            Ok(Command::SentinelEnvUnset {
                identity: Identity::Session,
                host: None,
                sentinel: "example-bundle/watch".to_owned(),
                name: "EXAMPLE_SETTING".to_owned(),
            })
        );
        for args in [
            strings(&[
                "host-env-set",
                "--sentinel",
                "w",
                "--harness",
                "claude",
                "A=b",
            ]),
            strings(&["host-env-list", "--sentinel", "w", "--harness", "claude"]),
            strings(&[
                "host-env-unset",
                "--sentinel",
                "w",
                "--harness",
                "claude",
                "A",
            ]),
        ] {
            assert_eq!(
                parse(args),
                Err(
                    "--sentinel and --harness name different settings scopes; pass one of them"
                        .to_owned()
                )
            );
        }
        assert_eq!(
            parse(strings(&[
                "host-env-set",
                "--sentinel",
                "w",
                "NO_ASSIGNMENT"
            ])),
            Err(
                "usage: tightbeam host-env-set [--host <host>] --sentinel <sentinel> NAME=VALUE"
                    .to_owned()
            )
        );
    }

    #[test]
    fn an_unflagged_call_takes_the_supervised_process_identity() {
        let none = FlagValues::default();
        assert_eq!(
            identity_from(&none, Some("sentinel:example-bundle/watch".to_owned())),
            Ok(Identity::Process(
                "sentinel:example-bundle/watch".to_owned()
            ))
        );
        assert_eq!(identity_from(&none, None), Ok(Identity::Session));
        assert_eq!(
            identity_from(&none, Some(String::new())),
            Ok(Identity::Session)
        );
        let flagged = FlagValues::from(HashMap::from([(
            "as-process".to_owned(),
            "watch".to_owned(),
        )]));
        assert_eq!(
            identity_from(&flagged, Some("sentinel:example-bundle/watch".to_owned())),
            Ok(Identity::Process("watch".to_owned()))
        );
        let as_user = FlagValues::from(HashMap::from([(
            "as-user".to_owned(),
            "sample-user".to_owned(),
        )]));
        assert_eq!(
            identity_from(&as_user, Some("sentinel:example-bundle/watch".to_owned())),
            Ok(Identity::User("sample-user".to_owned()))
        );
    }

    #[test]
    fn host_env_set_requires_host_harness_and_assignment() {
        for args in [
            strings(&["host-env-set", "EXAMPLE_OVERLAY_VAR=value"]),
            strings(&[
                "host-env-set",
                "--host",
                "testhost-a",
                "EXAMPLE_OVERLAY_VAR=value",
            ]),
            strings(&[
                "host-env-set",
                "--host",
                "testhost-a",
                "--harness",
                "claude",
                "EXAMPLE_OVERLAY_VAR",
            ]),
        ] {
            assert_eq!(
                parse(args),
                Err(
                    "usage: tightbeam host-env-set --host <host> --harness <harness> NAME=VALUE"
                        .to_owned()
                )
            );
        }
    }

    #[test]
    fn host_toolchain_set_refuses_missing_or_non_string_directory_lists() {
        let usage =
            "usage: tightbeam host-toolchain-set --host <host> --dirs '<json-array>'".to_owned();

        assert_eq!(
            parse(strings(&["host-toolchain-set", "--host", "testhost-a"])),
            Err(usage.clone())
        );
        assert_eq!(
            parse(strings(&["host-toolchain-set", "--dirs", r#"["/tools"]"#,])),
            Err(usage)
        );
        assert_eq!(
            parse(strings(&[
                "host-toolchain-set",
                "--host",
                "testhost-a",
                "--dirs",
                r#"[1]"#,
            ])),
            Err("--dirs must be a JSON array of strings: \
                 invalid type: integer `1`, expected a string at line 1 column 2"
                .to_owned())
        );
    }

    /// `--help` was consumed before the command was ever looked at, so every
    /// subcommand answered with the whole manual — the operator asking about one
    /// command got 150 lines and had to find the answer themselves.
    #[test]
    fn a_named_command_gets_its_own_help_not_the_manual() {
        for args in [
            strings(&["assimilate", "--help"]),
            strings(&["assimilate", "-h"]),
            strings(&["help", "assimilate"]),
        ] {
            assert_eq!(
                parse(args),
                Ok(Command::CommandHelp("assimilate".to_owned()))
            );
        }
    }

    #[test]
    fn command_help_is_that_command_and_its_indented_lines_only() {
        let entry =
            render_command_help(Some(&crate::harnesses::catalog().unwrap()), "assimilate").unwrap();

        assert!(entry.starts_with("  assimilate <ssh-dest>"));
        assert!(entry.contains("[--dry-run]"), "{entry}");
        assert!(entry.contains("node, npm, rsync"), "{entry}");
        assert!(
            entry.contains("HARNESS CLIs ARE YOURS TO INSTALL"),
            "{entry}"
        );
        assert!(
            !entry.contains("DISCOVERY:") && !entry.contains("  doctor "),
            "the entry must stop at its own last line: {entry}"
        );
    }

    #[test]
    fn grouped_command_help_includes_each_form() {
        let identity = render_command_help(None, "identity").unwrap();
        assert!(identity.contains("identity current"));
        assert!(identity.contains("identity apply"));
        assert!(!identity.contains("subtree-guidance"));

        let host_env = render_command_help(None, "host-env-set").unwrap();
        assert!(host_env.contains("--harness"));
        assert!(host_env.contains("--sentinel"));
    }

    #[test]
    fn tune_legal_forms_are_typed_as_one_control_and_dispatch_separate_fields() {
        let cases = [
            (
                strings(&[
                    "tune",
                    "--session",
                    "agent:coder:x s_1",
                    "--harness",
                    "codex",
                    "--model",
                    "provider-offered-model-x91",
                    "--effort",
                    "high",
                    "--context",
                    "1m",
                    "--as",
                    "owner",
                ]),
                serde_json::json!({
                    "as": "owner",
                    "verb": "tune",
                    "sessionKey": "agent:coder:x s_1",
                    "params": {
                        "setting": "set_harness",
                        "harness": "codex",
                        "model": "provider-offered-model-x91",
                        "effort": "high",
                        "context": "1m"
                    }
                }),
            ),
            (
                strings(&[
                    "tune",
                    "--session",
                    "agent:coder:x s_1",
                    "--harness",
                    "codex",
                ]),
                serde_json::json!({
                    "verb": "tune",
                    "sessionKey": "agent:coder:x s_1",
                    "params": {"setting": "set_harness", "harness": "codex"}
                }),
            ),
            (
                strings(&[
                    "tune",
                    "--session",
                    "agent:coder:x s_1",
                    "--model",
                    "claude-fable-5[1m]",
                    "--effort",
                    "high",
                    "--as-user",
                    "nora",
                ]),
                serde_json::json!({
                    "asUser": "nora",
                    "verb": "tune",
                    "sessionKey": "agent:coder:x s_1",
                    "params": {
                        "setting": "set_model",
                        "model": "claude-fable-5[1m]",
                        "effort": "high"
                    }
                }),
            ),
            (
                strings(&[
                    "tune",
                    "--session",
                    "agent:coder:x s_1",
                    "--effort",
                    "xhigh",
                ]),
                serde_json::json!({
                    "verb": "tune",
                    "sessionKey": "agent:coder:x s_1",
                    "params": {"setting": "set_reasoning", "reasoningLevel": "xhigh"}
                }),
            ),
            (
                strings(&["tune", "--session", "agent:coder:x s_1", "--fast", "on"]),
                serde_json::json!({
                    "verb": "tune",
                    "sessionKey": "agent:coder:x s_1",
                    "params": {"setting": "set_fast_mode", "fastMode": "on"}
                }),
            ),
            (
                strings(&["tune", "--session", "agent:coder:x s_1", "--host", "worker"]),
                serde_json::json!({
                    "verb": "tune",
                    "sessionKey": "agent:coder:x s_1",
                    "params": {"setting": "set_host", "host": "worker"}
                }),
            ),
        ];

        for (args, expected) in cases {
            let command = parse(args).expect("legal tune form parses");
            let request = crate::dispatch::build_request(&command).expect("tune dispatches");
            assert_eq!(request.path, "/agent/dispatch");
            assert_eq!(
                serde_json::from_str::<serde_json::Value>(&request.body_json).unwrap(),
                expected
            );
        }
    }

    #[test]
    fn tune_rejects_illegal_combinations_before_dispatch() {
        for args in [
            strings(&["tune", "--model", "gpt-5.6-sol"]),
            strings(&["tune", "--session", "s_1"]),
            strings(&["tune", "--session", "s_1", "--context", "1m"]),
            strings(&[
                "tune",
                "--session",
                "s_1",
                "--harness",
                "codex",
                "--fast",
                "on",
            ]),
            strings(&[
                "tune",
                "--session",
                "s_1",
                "--model",
                "gpt-5.6-sol",
                "--fast",
                "on",
            ]),
            strings(&["tune", "--session", "s_1", "--fast", "yes"]),
            strings(&["tune", "--session", "s_1", "--model", "gpt-5.6-sol[high]"]),
            strings(&["tune", "--session", "s_1", "--model", ""]),
            strings(&["tune", "--session", "s_1", "--host", ""]),
            strings(&[
                "tune",
                "--session",
                "s_1",
                "--host",
                "worker",
                "--effort",
                "high",
            ]),
            strings(&[
                "tune",
                "--session",
                "s_1",
                "--host",
                "worker",
                "--model",
                "model",
            ]),
            strings(&[
                "tune",
                "--session",
                "s_1",
                "--effort",
                "high",
                "--unknown",
                "value",
            ]),
        ] {
            assert!(parse(args).is_err());
        }
    }

    #[test]
    fn github_onboard_is_host_local_and_has_no_api_key_path() {
        assert_eq!(
            parse(strings(&[
                "onboard",
                "github",
                "--hostname",
                "github.example"
            ])),
            Ok(Command::Onboard {
                identity: Identity::Session,
                owner_user_id: None,
                provider: "github".to_owned(),
                api_key: false,
                daemon_credential: false,
                endpoint: None,
                provider_name: None,
                hostname: Some("github.example".to_owned()),
                remote: None,
                account: None,
                label: None,
            })
        );
        assert_eq!(
            parse(strings(&[
                "onboard",
                "github",
                "--remote",
                "https://github.com/example/project.git"
            ])),
            Ok(Command::Onboard {
                identity: Identity::Session,
                owner_user_id: None,
                provider: "github".to_owned(),
                api_key: false,
                daemon_credential: false,
                endpoint: None,
                provider_name: None,
                hostname: None,
                remote: Some("https://github.com/example/project.git".to_owned()),
                account: None,
                label: None,
            })
        );
        assert_eq!(
            parse(strings(&["onboard", "github", "--as-user", "sample-user"])),
            Err(
                "tightbeam onboard github is host-local and does not accept identity flags"
                    .to_owned()
            )
        );
        assert_eq!(
            parse(strings(&["onboard", "github", "--api-key"])),
            Err(
                "tightbeam onboard github does not accept --api-key; use GitHub CLI browser/device auth"
                    .to_owned()
            )
        );
        assert_eq!(
            parse(strings(&["onboard", "openai", "--hostname", "github.com"])),
            Err("--hostname is only valid for tightbeam onboard github".to_owned())
        );
    }

    #[test]
    fn cursor_onboard_requires_an_api_key_and_carries_it_on_stdin() {
        // Cursor is api-key-only: with --api-key it parses, and the flag is a
        // boolean so the secret never lands in argv.
        assert_eq!(
            parse(strings(&["onboard", "cursor", "--api-key"])),
            Ok(Command::Onboard {
                identity: Identity::Session,
                owner_user_id: None,
                provider: "cursor".to_owned(),
                api_key: true,
                daemon_credential: false,
                endpoint: None,
                provider_name: None,
                hostname: None,
                remote: None,
                account: None,
                label: None,
            })
        );
        // Without --api-key there is no subscription path to fall back to, so it
        // refuses at parse time rather than routing an empty subscription begin.
        assert_eq!(
            parse(strings(&["onboard", "cursor"])),
            Err(
                "tightbeam onboard cursor requires --api-key; Cursor has no subscription login"
                    .to_owned()
            )
        );
    }

    #[test]
    fn opencode_go_onboard_is_api_key_only() {
        assert_eq!(
            parse(strings(&[
                "onboard",
                "opencode-go",
                "--api-key",
                "--as-user",
                "sample-user"
            ])),
            Ok(Command::Onboard {
                identity: Identity::User("sample-user".to_owned()),
                owner_user_id: None,
                provider: "opencode-go".to_owned(),
                api_key: true,
                daemon_credential: false,
                endpoint: None,
                provider_name: None,
                hostname: None,
                remote: None,
                account: None,
                label: None,
            })
        );
        assert_eq!(
            parse(strings(&["onboard", "opencode-go"])),
            Err(
                "tightbeam onboard opencode-go requires --api-key, --daemon-credential or --account; OpenCode Go has no subscription onboarding path"
                    .to_owned()
            )
        );

        assert_eq!(
            parse(strings(&[
                "onboard",
                "opencode-go",
                "--daemon-credential",
                "--as-user",
                "sample-user"
            ])),
            Ok(Command::Onboard {
                identity: Identity::User("sample-user".to_owned()),
                owner_user_id: None,
                provider: "opencode-go".to_owned(),
                api_key: false,
                daemon_credential: true,
                endpoint: None,
                provider_name: None,
                hostname: None,
                remote: None,
                account: None,
                label: None,
            })
        );

        assert_eq!(
            parse(strings(&[
                "onboard",
                "opencode-go",
                "--api-key",
                "--daemon-credential"
            ])),
            Err("--daemon-credential and --api-key are mutually exclusive".to_owned())
        );
    }

    #[test]
    fn local_openai_onboard_requires_endpoint_and_name() {
        assert_eq!(
            parse(strings(&[
                "onboard",
                "local-openai",
                "--name",
                "spark",
                "--endpoint",
                "https://spark.example/v1",
                "--as-user",
                "sample-user"
            ])),
            Ok(Command::Onboard {
                identity: Identity::User("sample-user".to_owned()),
                owner_user_id: None,
                provider: "local-openai".to_owned(),
                api_key: false,
                daemon_credential: false,
                endpoint: Some("https://spark.example/v1".to_owned()),
                provider_name: Some("spark".to_owned()),
                hostname: None,
                remote: None,
                account: None,
                label: None,
            })
        );
        assert_eq!(
            parse(strings(&[
                "onboard",
                "local-openai",
                "--as-user",
                "sample-user"
            ])),
            Err("tightbeam onboard local-openai requires --endpoint URL".to_owned())
        );
        assert_eq!(
            parse(strings(&[
                "onboard",
                "local-openai",
                "--endpoint",
                "https://spark.example/v1",
                "--as-user",
                "sample-user"
            ])),
            Err("tightbeam onboard local-openai requires --name NAME".to_owned())
        );
        assert_eq!(
            parse(strings(&[
                "onboard",
                "openai",
                "--endpoint",
                "https://x/v1"
            ])),
            Err("--endpoint is only valid for tightbeam onboard local-openai".to_owned())
        );
    }

    #[test]
    fn resume_claim_requires_exact_session_and_positive_sequence() {
        assert!(matches!(
            parse(strings(&["resume-claim", "--session", "held-session", "--seq", "42"])),
            Ok(Command::ResumeClaim { session_key, turn_seq: 42, .. }) if session_key == "held-session"
        ));
        for seq in ["0", "-1", "garbage"] {
            assert!(
                parse(strings(&[
                    "resume-claim",
                    "--session",
                    "held-session",
                    "--seq",
                    seq
                ]))
                .is_err()
            );
        }
        assert!(parse(strings(&["resume-claim", "--seq", "42"])).is_err());
    }

    #[test]
    fn settlement_sends_sequence_validity_to_gateway_and_keeps_malformed_values_local() {
        let argv = [
            "settle-turn",
            "--session",
            "k1",
            "--seq",
            "0007",
            "--outcome",
            "cancel",
            "--reason",
            "stale",
            "--key",
            "one",
            "--as-user",
            "nora",
        ];
        assert_eq!(
            parse(strings(&argv)),
            Ok(Command::SettleTurn {
                identity: Identity::User("nora".to_owned()),
                session_key: "k1".to_owned(),
                turn_seq: "7".to_owned(),
                outcome: "cancel".to_owned(),
                reason: "stale".to_owned(),
                idempotency_key: "one".to_owned(),
            })
        );
        for seq in ["0", "-1"] {
            let mut invalid = argv;
            invalid[4] = seq;
            assert!(matches!(
                parse(strings(&invalid)),
                Ok(Command::SettleTurn { turn_seq, .. }) if turn_seq == seq
            ));
        }
        for seq in ["9223372036854775808", "abc"] {
            let mut invalid = argv;
            invalid[4] = seq;
            assert!(parse(strings(&invalid)).is_err(), "accepted {seq}");
        }
        let mut invalid = argv;
        invalid[6] = "delivered";
        assert_eq!(
            parse(strings(&invalid)),
            Err("--outcome must be cancel or fail".to_owned())
        );
    }

    #[test]
    fn session_connect_accepts_session_identity_or_one_explicit_identity() {
        let session_key = "agent:main/example";
        let usage = "usage: tightbeam session-connect --session <sessionKey> [--as-user <userId> | --as-process <name>]";

        assert_eq!(
            parse(strings(&[
                "session-connect",
                "--session",
                session_key,
                "--as-user",
                "alice",
            ])),
            Ok(Command::SessionConnect {
                identity: Identity::User("alice".to_owned()),
                session_key: session_key.to_owned(),
            })
        );
        assert_eq!(
            parse(strings(&[
                "session-connect",
                "--session",
                session_key,
                "--as-process",
                "agent",
            ])),
            Ok(Command::SessionConnect {
                identity: Identity::Process("agent".to_owned()),
                session_key: session_key.to_owned(),
            })
        );

        assert_eq!(
            parse(strings(&["session-connect", "--session", session_key])),
            Ok(Command::SessionConnect {
                identity: Identity::Session,
                session_key: session_key.to_owned(),
            })
        );

        for argv in [
            vec![
                "session-connect",
                "--session",
                session_key,
                "--as-user",
                "alice",
                "--as-process",
                "agent",
            ],
            vec![
                "session-connect",
                "--session",
                session_key,
                "--as",
                "reader",
            ],
        ] {
            assert_eq!(parse(strings(&argv)), Err(usage.to_owned()));
        }
    }

    #[test]
    fn work_item_close_rejects_invalid_or_missing_reason() {
        for argv in [
            vec!["work-item-close", "wi_1", "--reason"],
            vec!["work-item-close", "wi_1", "--reason", "failed"],
            vec![
                "work-item-close",
                "wi_1",
                "--reason",
                "completed",
                "--reason",
                "canceled",
            ],
        ] {
            assert!(parse(strings(&argv)).is_err());
        }
    }

    #[test]
    fn capacity_grammar_rejects_invalid_options() {
        assert_eq!(
            parse(strings(&[
                "capacity",
                "--refresh",
                "--account",
                "acct_example",
                "--json",
                "--as-user",
                "operator"
            ])),
            Ok(Command::Capacity {
                identity: Identity::User("operator".into()),
                action: CapacityAction::Show {
                    account: Some("acct_example".into()),
                    refresh: true
                },
                json: true,
            })
        );
        for args in [
            &["capacity", "history"][..],
            &["capacity", "watch", "--refresh"],
            &["capacity", "health", "--account", "acct_example"],
            &["capacity", "show", "--account", "--json"],
            &["capacity", "show", "--json", "--json"],
            &["capacity", "show", "--as", "operator"],
        ] {
            assert!(parse(strings(args)).is_err(), "{args:?}");
        }
    }

    #[test]
    fn help_uses_only_supplied_projection_names() {
        let catalog = HarnessCatalog {
            harnesses: vec![crate::harnesses::HarnessProjection {
                satellite: true,
                providers: None,
                wire_name: "third".to_owned(),
                install_package: "third-package".to_owned(),
                cli_binary: "third-cli".to_owned(),
                process_markers: vec!["third-marker".to_owned()],
            }],
        };
        let help = render_help(Some(&catalog));
        assert!(help.contains("third"));
        assert!(!help.contains("claude"));
        assert!(!help.contains("codex"));
    }

    #[test]
    fn numeric_domain_limits_are_sent_to_gateway() {
        let priority = parse(strings(&[
            "work-item-create",
            "--title",
            "Priority",
            "--priority",
            "9",
        ]))
        .unwrap();
        let priority_body = crate::dispatch::build_request(&priority).unwrap().body_json;
        let priority_request: serde_json::Value = serde_json::from_str(&priority_body).unwrap();
        assert_eq!(priority_request["params"]["priority"], 9);

        let negative_priority = parse(strings(&[
            "work-item-create",
            "--title",
            "Priority",
            "--priority",
            "-1",
        ]))
        .unwrap();
        let negative_priority_body = crate::dispatch::build_request(&negative_priority)
            .unwrap()
            .body_json;
        let negative_priority_request: serde_json::Value =
            serde_json::from_str(&negative_priority_body).unwrap();
        assert_eq!(negative_priority_request["params"]["priority"], -1);

        let default_priority = parse(strings(&["config", "set", "default-priority", "9"])).unwrap();
        let config_body = crate::dispatch::build_request(&default_priority)
            .unwrap()
            .body_json;
        let config_request: serde_json::Value = serde_json::from_str(&config_body).unwrap();
        assert_eq!(config_request["params"]["value"], 9);

        let mementos = parse(strings(&[
            "mementos",
            "--record",
            "assignment:example",
            "--history",
            "--limit",
            "0",
        ]))
        .unwrap();
        let mementos_body = crate::dispatch::build_request(&mementos).unwrap().body_json;
        let mementos_request: serde_json::Value = serde_json::from_str(&mementos_body).unwrap();
        assert_eq!(mementos_request["params"]["limit"], 0);

        assert!(
            parse(strings(&[
                "work-item-create",
                "--title",
                "Priority",
                "--priority",
                "not-a-number",
            ]))
            .is_err()
        );
        assert!(
            parse(strings(&[
                "work-item-create",
                "--title",
                "Priority",
                "--priority",
                "-0",
            ]))
            .is_err()
        );
    }

    #[test]
    fn fixture_projection_drives_spawn_validation_and_assimilation_defaults() {
        let catalog = HarnessCatalog {
            harnesses: vec![crate::harnesses::HarnessProjection {
                satellite: true,
                providers: None,
                wire_name: "fixture".to_owned(),
                install_package: "fixture-package".to_owned(),
                cli_binary: "fixture".to_owned(),
                process_markers: vec!["fixture-acp".to_owned()],
            }],
        };
        assert!(matches!(
            parse_with_catalog(strings(&[
                "spawn",
                "--display",
                "Fixture",
                "--key",
                "fixture-key",
                "--harness",
                "fixture",
                "--model",
                "fixture-model",
                "--as-user",
                "sample-user",
            ]), &catalog),
            Ok(Command::Spawn {
                harness: Some(ref harness),
                ..
            }) if harness == "fixture"
        ));

        assert!(matches!(
            parse_with_catalog(
                strings(&[
                    "spawn",
                    "--display",
                    "Unknown",
                    "--key",
                    "unknown-key",
                    "--harness",
                    "codex",
                    "--as-user",
                    "sample-user",
                ]),
                &catalog
            ),
            Ok(Command::Spawn { harness: Some(ref harness), .. }) if harness == "codex"
        ));

        assert!(matches!(
            parse_with_catalog(strings(&[
                "assimilate",
                "sample-user@host",
                "--as-user",
                "sample-user",
            ]), &catalog),
            Ok(Command::Assimilate(AssimilateArgs { harnesses, catalog: parsed_catalog, .. }))
                if harnesses == vec!["fixture".to_owned()]
                    && parsed_catalog == catalog
        ));
    }

    #[test]
    fn assimilation_omits_local_only_harnesses_in_a_live_projection() {
        let catalog = HarnessCatalog {
            harnesses: vec![
                crate::harnesses::HarnessProjection {
                    wire_name: "fixture".to_owned(),
                    install_package: "fixture-package".to_owned(),
                    cli_binary: "fixture".to_owned(),
                    process_markers: vec![],
                    satellite: true,
                    providers: None,
                },
                crate::harnesses::HarnessProjection {
                    wire_name: "local-only-fixture".to_owned(),
                    install_package: "local-only-package".to_owned(),
                    cli_binary: "local-only-cli".to_owned(),
                    process_markers: vec![],
                    satellite: false,
                    providers: None,
                },
            ],
        };

        assert!(matches!(
            parse_with_catalog(
                strings(&["assimilate", "worker.local", "--as-user", "sample-user"]),
                &catalog
            ),
            Ok(Command::Assimilate(AssimilateArgs { harnesses, .. }))
                if harnesses == vec!["fixture".to_owned()]
        ));

        assert!(matches!(
            parse_with_catalog(
                strings(&[
                    "assimilate",
                    "worker.local",
                    "--harness",
                    "local-only-fixture",
                    "--as-user",
                    "sample-user",
                ]),
                &catalog
            ),
            Err(reason) if reason == "harness is local-only and cannot be assimilated: local-only-fixture"
        ));
    }

    #[test]
    fn role_bind_selects_one_office_and_session() {
        assert_eq!(
            parse(strings(&[
                "role-bind",
                "--role",
                "product-office",
                "--session",
                "agent:successor",
                "--as-user",
                "owner",
            ])),
            Ok(Command::RoleBind {
                identity: Identity::User("owner".to_owned()),
                role: "product-office".to_owned(),
                session_key: "agent:successor".to_owned(),
            })
        );

        for args in [
            vec!["role-bind", "--session", "agent:successor"],
            vec!["role-bind", "--role", "product-office"],
            vec![
                "role-bind",
                "--role",
                "product-office",
                "--session",
                "agent:successor",
                "--key",
                "unused",
            ],
        ] {
            assert!(parse(strings(&args)).is_err());
        }
    }

    // The blocking code-review finding on the first cut: the CLI attached roster
    // filters to BOTH topline modes and sent them, while the reader selects solely
    // by assignment id — so `--assignments X --state closed` could return an OPEN
    // item after the CLI had promised the filter was applied.
    #[test]
    fn execution_map_state_is_a_closed_enum() {
        for prefix in [
            vec!["execution-map"],
            vec!["execution-map-select", "--under", "wi_example"],
        ] {
            for state in ["all", "opne", ""] {
                let mut args = prefix.clone();
                args.extend(["--state", state, "--as-user", "owner"]);
                assert_eq!(
                    parse(strings(&args)).unwrap_err(),
                    format!("bad --state value: {state} (use open, iceboxed, closed, or failed)")
                );
            }
            let mut args = prefix.clone();
            args.extend(["--as-user", "owner", "--state"]);
            assert_eq!(
                parse(strings(&args)).unwrap_err(),
                "bad --state value:  (use open, iceboxed, closed, or failed)"
            );
            let mut args = prefix.clone();
            args.extend(["--as-user", "owner"]);
            let command = parse(strings(&args)).unwrap();
            let body = crate::dispatch::build_request(&command).unwrap().body_json;
            assert!(!body.contains(r#""state":"#));
            for state in ["open", "iceboxed", "closed", "failed"] {
                let mut args = prefix.clone();
                args.extend(["--state", state, "--as-user", "owner"]);
                let command = parse(strings(&args)).unwrap();
                let body = crate::dispatch::build_request(&command).unwrap().body_json;
                assert!(body.contains(&format!(r#""state":"{state}""#)));
            }
        }
    }

    #[test]
    fn assignment_selection_refuses_every_roster_filter() {
        for (flag, value) in [
            ("origin", "user"),
            ("owner", "sample-user"),
            ("state", "closed"),
            ("quiet-over", "2h"),
            ("spec", "topline-map-v1"),
            ("spec-sha", &"a".repeat(64)[..]),
            ("session", "agent:coder:app"),
        ] {
            let error = parse(strings(&[
                "execution-map-select",
                "--assignments",
                "asg_x",
                &format!("--{flag}"),
                value,
                "--as-user",
                "sample-user",
            ]))
            .expect_err(&format!("--{flag} must be refused in assignment mode"));

            assert!(
                error.contains("takes no roster filters") && error.contains(&format!("--{flag}")),
                "refusal must NAME the offered flag, got: {error}"
            );
        }
    }

    // The structural half: assignment selection has no filters field, so nothing
    // can be attached to it, and the built request carries only the id list. This
    // is what fails if someone re-attaches filters to this mode.
    // --under keeps its filters: the fix narrows assignment mode ONLY.
    #[test]
    fn under_selection_still_carries_roster_filters() {
        let command = parse(strings(&[
            "execution-map-select",
            "--under",
            "wi_abc",
            "--state",
            "closed",
            "--origin",
            "user",
            "--as-user",
            "sample-user",
        ]))
        .expect("--under with filters parses");

        match &command {
            Command::Topline {
                selection: ToplineSelection::Under { filters, .. },
                ..
            } => {
                assert_eq!(filters.state.as_deref(), Some("closed"));
                assert_eq!(filters.origin.as_deref(), Some("user"));
            }
            other => panic!("expected --under selection, got {other:?}"),
        }

        let body = crate::dispatch::build_request(&command)
            .expect("under selection dispatches")
            .body_json;

        assert!(body.contains(r#""under":"wi_abc""#), "got {body}");
        assert!(body.contains(r#""state":"closed""#), "got {body}");
    }

    #[test]
    fn parses_all_duration_units() {
        assert_eq!(parse_after("30s"), Ok("30000".to_owned()));
        assert_eq!(parse_after("5m"), Ok("300000".to_owned()));
        assert_eq!(parse_after("2h"), Ok("7200000".to_owned()));
        assert_eq!(parse_after("250ms"), Ok("250".to_owned()));
        assert_eq!(
            parse_after("18446744073709551616ms"),
            Ok("18446744073709552000".to_owned())
        );
        assert_eq!(
            parse_after("soon"),
            Err("bad --after value: soon (use e.g. 30s, 5m, 2h)".to_owned())
        );
    }

    fn described_fixture(strict: bool) -> CommandSpec {
        let document = serde_json::json!({
            "version": 1,
            "commands": {
                "example-new": {
                    "surface": "cli",
                    "callers": ["session", "organization"],
                    "target": "none",
                    "effects": [],
                    "strict": strict,
                    "params": {
                        "subject": {"type": "string", "positional": 1, "required": true},
                        "count": {"type": "integer"},
                        "tags": {"type": "array"},
                        "meta": {"type": "object"},
                        "all": {"type": "boolean"},
                        "messageId": {"type": "string", "flag": "message"},
                        "turnSeq": {"type": "integer", "substrateOnly": true}
                    },
                    "exactlyOne": [["all", "messageId"]]
                }
            }
        });
        crate::command_contract::parse(&document.to_string()).unwrap()["example-new"].clone()
    }

    fn parse_described_args(strict: bool, args: &[&str]) -> Result<Command, String> {
        parse_described(&described_fixture(strict), &split_args(strings(args)))
    }

    #[test]
    fn a_described_command_parses_each_parameter_by_its_description() {
        let command = parse_described_args(
            true,
            &[
                "example-new",
                "the subject",
                "--count",
                "-3",
                "--tags",
                r#"["a"]"#,
                "--meta",
                r#"{"k":1}"#,
                "--message",
                "m_1",
                "--as-process",
                "contract",
            ],
        )
        .unwrap();
        assert_eq!(
            command,
            Command::Described {
                identity: Identity::Process("contract".to_owned()),
                verb: "example-new".to_owned(),
                params: vec![
                    ("count".to_owned(), serde_json::json!(-3)),
                    ("messageId".to_owned(), serde_json::json!("m_1")),
                    ("meta".to_owned(), serde_json::json!({"k": 1})),
                    ("subject".to_owned(), serde_json::json!("the subject")),
                    ("tags".to_owned(), serde_json::json!(["a"])),
                ],
            }
        );
        let request = crate::dispatch::build_request(&command).unwrap();
        assert_eq!(request.path, "/agent/dispatch");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&request.body_json).unwrap(),
            serde_json::json!({
                "asProcess": "contract",
                "verb": "example-new",
                "params": {
                    "count": -3,
                    "messageId": "m_1",
                    "meta": {"k": 1},
                    "subject": "the subject",
                    "tags": ["a"]
                }
            })
        );
        assert_eq!(
            parse_described_args(true, &["example-new", "s", "--all"]),
            Ok(Command::Described {
                identity: Identity::Session,
                verb: "example-new".to_owned(),
                params: vec![
                    ("all".to_owned(), serde_json::json!(true)),
                    ("subject".to_owned(), serde_json::json!("s")),
                ],
            })
        );
    }

    #[test]
    fn a_described_command_refuses_what_its_description_does_not_allow() {
        let usage = described_usage(&described_fixture(true));
        assert_eq!(
            usage,
            "usage: tightbeam example-new <subject> (--all | --message <messageId>) \
             [--count <count>] [--meta <meta>] [--tags <tags>]"
        );
        for (args, error) in [
            (vec!["example-new", "--all"], usage.clone()),
            (vec!["example-new", "s", "extra", "--all"], usage.clone()),
            (vec!["example-new", "s"], usage.clone()),
            (
                vec!["example-new", "s", "--all", "--message", "m"],
                usage.clone(),
            ),
            (
                vec!["example-new", "s", "--message", "m", "--message", "n"],
                usage.clone(),
            ),
            (
                vec!["example-new", "s", "--all", "--count", "1.5"],
                r#"--count requires an integer, got "1.5""#.to_owned(),
            ),
            (
                vec!["example-new", "s", "--all", "--meta", "[1]"],
                "--meta requires a JSON object".to_owned(),
            ),
            (
                vec!["example-new", "s", "--all", "--tags", "{}"],
                "--tags requires a JSON array".to_owned(),
            ),
            (
                vec!["example-new", "s", "--message", ""],
                "--message requires a value".to_owned(),
            ),
            (
                vec!["example-new", "s", "--all", "--turn-seq", "1"],
                "usage: tightbeam example-new does not accept --turn-seq".to_owned(),
            ),
        ] {
            assert_eq!(parse_described_args(true, &args), Err(error), "{args:?}");
        }
    }

    #[test]
    fn a_lenient_described_command_ignores_an_undescribed_flag_and_reports_it() {
        let parsed = split_args(strings(&["example-new", "s", "--all", "--bogus", "1"]));
        assert!(parse_described(&described_fixture(false), &parsed).is_ok());
        assert_eq!(parsed.ignored_flags(), vec!["bogus".to_owned()]);
    }

    #[test]
    fn help_gains_an_entry_for_a_described_command_the_manual_lacks() {
        let fixture = described_fixture(true);
        let packaged = &crate::command_contract::commands()["harklight-retry"];
        let help = with_described_commands(
            "Commands:\n  harklight-retry --all\n".to_owned(),
            [&fixture, packaged].into_iter(),
        );
        assert_eq!(
            help,
            "Commands:\n  harklight-retry --all\n\nDescribed commands:\n  example-new <subject> \
             (--all | --message <messageId>) [--count <count>] [--meta <meta>] [--tags <tags>]\n      \
             Described in the wire command description.\n"
        );
    }

    fn ignored(args: &[&str]) -> (bool, Vec<String>) {
        let (result, ignored) = parse_with_ignored_flags(strings(args));
        (result.is_ok(), ignored)
    }

    #[test]
    fn a_flag_the_command_never_reads_is_reported_as_ignored() {
        assert_eq!(
            ignored(&[
                "wake",
                "--session",
                "agent:x",
                "--prompt",
                "go",
                "--wrok-item",
                "wi_x"
            ]),
            (true, vec!["wrok-item".to_owned()])
        );
        assert_eq!(
            ignored(&[
                "spawn",
                "--display",
                "x",
                "--bogus",
                "1",
                "--unused-switch",
                "2"
            ]),
            (true, vec!["bogus".to_owned(), "unused-switch".to_owned()])
        );
    }

    #[test]
    fn flags_the_command_reads_are_not_reported() {
        // Read through the flag map, through identity, and as presence flags.
        assert_eq!(
            ignored(&[
                "wake",
                "--session",
                "agent:x",
                "--prompt",
                "go",
                "--assignment",
                "asg_x",
                "--after-turn",
                "--as",
                "role",
            ]),
            (true, Vec::new())
        );
        // Read only through the repeated-flag list.
        assert_eq!(
            ignored(&[
                "fact-producer-claim",
                "--producer",
                "p",
                "--kind",
                "a.b",
                "--kind",
                "c.d",
                "--live-for",
                "1m",
            ]),
            (true, Vec::new())
        );
    }

    #[test]
    fn refused_and_help_command_lines_report_no_ignored_flags() {
        assert_eq!(
            ignored(&["harklight-retry", "--all", "--bogus", "1"]),
            (false, Vec::new())
        );
        assert_eq!(
            ignored(&["wake", "--help", "--bogus", "1"]),
            (true, Vec::new())
        );
        assert_eq!(ignored(&["help", "--bogus", "1"]), (true, Vec::new()));
    }

    fn wake_times(trigger: &[&str]) -> Result<(Option<String>, Option<String>), String> {
        let mut args = vec!["wake", "--session", "agent:holder", "--prompt", "continue"];
        args.extend_from_slice(trigger);
        match parse(strings(&args))? {
            Command::Wake { after_ms, at, .. } => Ok((after_ms, at)),
            other => panic!("{trigger:?} parsed as {other:?}"),
        }
    }

    #[test]
    fn wake_at_keeps_every_finite_number_form() {
        for (input, expected) in [
            ("1767225600000", "1767225600000"),
            ("+1767225600000", "1767225600000"),
            ("0x10", "16"),
            ("0X10", "16"),
            ("0b10", "2"),
            ("0B10", "2"),
            ("0o10", "8"),
            ("0O10", "8"),
            ("1767225600000.0", "1767225600000"),
            ("1.5", "1.5"),
            ("1.7672256e12", "1767225600000"),
            ("1e21", "1e+21"),
            ("-5", "-5"),
            ("-0", "0"),
            (" 123 ", "123"),
            ("\u{feff}123\u{feff}", "123"),
            (" ", "0"),
        ] {
            assert_eq!(
                wake_times(&["--at", input]),
                Ok((None, Some(expected.to_owned()))),
                "--at {input:?}"
            );
        }
    }

    #[test]
    fn wake_at_refuses_a_value_that_is_not_a_finite_number() {
        for input in [
            "abc",
            "Infinity",
            "+Infinity",
            "-Infinity",
            "0x",
            "0xZ",
            "1x",
            "NaN",
        ] {
            assert_eq!(
                wake_times(&["--at", input]),
                Err(format!(
                    "bad --at value: {input} (use epoch milliseconds, e.g. 1767225600000)"
                )),
                "--at {input:?}"
            );
        }
    }

    #[test]
    fn wake_after_keeps_every_duration_form_and_refuses_others() {
        for (input, expected) in [
            ("500ms", "500"),
            ("30s", "30000"),
            ("30m", "1800000"),
            ("3h", "10800000"),
            ("0s", "0"),
        ] {
            assert_eq!(
                wake_times(&["--after", input]),
                Ok((Some(expected.to_owned()), None)),
                "--after {input:?}"
            );
        }
        for input in ["abc", "30", "1.5h", "-1m", "3d", "m"] {
            assert_eq!(
                wake_times(&["--after", input]),
                Err(format!("bad --after value: {input} (use e.g. 30s, 5m, 2h)")),
                "--after {input:?}"
            );
        }
    }

    #[test]
    fn wake_refuses_an_empty_or_missing_time_and_an_overflowing_duration() {
        for (trigger, error) in [
            (&["--at"][..], "--at requires a time in epoch milliseconds"),
            (
                &["--at", ""][..],
                "--at requires a time in epoch milliseconds",
            ),
            (&["--after"][..], "--after requires a duration such as 30m"),
            (
                &["--after", ""][..],
                "--after requires a duration such as 30m",
            ),
        ] {
            // The time flag comes last, so a missing value is not the next flag.
            let mut args = vec!["wake", "--session", "agent:holder", "--prompt", "continue"];
            args.extend_from_slice(trigger);
            assert_eq!(
                parse(strings(&args)).map(|_| ()),
                Err(error.to_owned()),
                "{trigger:?}"
            );
        }
        let huge = format!("{}m", "9".repeat(400));
        assert_eq!(
            wake_times(&["--after", &huge]),
            Err(format!("bad --after value: {huge} (use e.g. 30s, 5m, 2h)"))
        );
        // Other duration flags send what they always have: here, a null deadline.
        let command = parse(strings(&[
            "operator-ask",
            "--question",
            "q",
            "--work-item",
            "wi_1",
            "--deadline",
            &huge,
        ]))
        .unwrap();
        let request = crate::dispatch::build_request(&command).unwrap();
        let sent: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
        assert_eq!(sent["params"]["deadline"], serde_json::Value::Null);
        assert!(sent["params"].as_object().unwrap().contains_key("deadline"));
        let huge_fallback = format!("{}h", "9".repeat(400));
        assert_eq!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--assignment",
                "asg_a",
                "--when-fact",
                "build-finished",
                "--fallback-after",
                &huge_fallback,
                "--prompt",
                "continue",
            ]))
            .map(|_| ()),
            Ok(())
        );
    }

    #[test]
    fn work_item_update_body_spellings_are_read_and_not_reported_as_ignored() {
        for (args, body) in [
            (
                &["work-item-update", "wi_1", "--clear-body"][..],
                serde_json::Value::Null,
            ),
            (
                &["work-item-update", "wi_1", "--body", "text"][..],
                serde_json::json!("text"),
            ),
            (
                &["work-item-update", "wi_1", "--body=text"][..],
                serde_json::json!("text"),
            ),
        ] {
            let (result, ignored) = parse_with_ignored_flags(strings(args));
            assert_eq!(ignored, Vec::<String>::new(), "{args:?}");
            let request = crate::dispatch::build_request(&result.unwrap()).unwrap();
            let sent: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
            assert_eq!(sent["params"]["body"], body, "{args:?}");
            assert_eq!(sent["params"]["workItemId"], "wi_1", "{args:?}");
        }
    }

    fn presence_fixture() -> CommandSpec {
        let document = serde_json::json!({
            "version": 1,
            "commands": {
                "example-new": {
                    "surface": "cli",
                    "callers": ["session", "organization"],
                    "target": "none",
                    "effects": [],
                    "params": {
                        "subject": {"type": "string", "positional": 1, "required": true},
                        "detail": {"type": "string", "positional": 2},
                        "preview": {"type": "boolean"},
                        "json": {"type": "array"}
                    }
                }
            }
        });
        crate::command_contract::parse(&document.to_string()).unwrap()["example-new"].clone()
    }

    fn sent_params(args: &[&str]) -> Result<serde_json::Value, String> {
        let fixture = presence_fixture();
        let parsed = split_args_with(strings(args), &|verb, flag| {
            (verb == "example-new")
                .then(|| flag_is_presence_in(&fixture, flag))
                .flatten()
        });
        let command = parse_described(&fixture, &parsed)?;
        let request = crate::dispatch::build_request(&command)?;
        let sent: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
        Ok(sent["params"].clone())
    }

    #[test]
    fn a_described_flag_type_decides_whether_it_takes_a_value_and_trailing_positions_may_be_left_out()
     {
        // "preview" is not one of the shared presence flags; the description makes it one.
        assert!(!BOOLEAN_FLAGS.contains(&"preview"));
        assert_eq!(
            sent_params(&["example-new", "--preview", "s", "more"]),
            Ok(serde_json::json!({"preview": true, "subject": "s", "detail": "more"}))
        );
        assert_eq!(
            sent_params(&["example-new", "--preview", "s"]),
            Ok(serde_json::json!({"preview": true, "subject": "s"}))
        );
        assert_eq!(
            sent_params(&["example-new", "s"]),
            Ok(serde_json::json!({"subject": "s"}))
        );
        // "json" is a shared presence flag, but this description gives it a value.
        assert!(BOOLEAN_FLAGS.contains(&"json"));
        assert_eq!(
            sent_params(&["example-new", "--json", "[1]", "s"]),
            Ok(serde_json::json!({"json": [1], "subject": "s"}))
        );
        let usage = described_usage(&presence_fixture());
        assert_eq!(
            usage,
            "usage: tightbeam example-new <subject> [<detail>] [--json <json>] [--preview]"
        );
        assert_eq!(
            sent_params(&["example-new", "--preview"]),
            Err(usage.clone())
        );
        assert_eq!(
            sent_params(&["example-new", "s", "more", "extra"]),
            Err(usage)
        );
    }

    #[test]
    fn replacement_wakes_require_an_assignment_and_cannot_replace_continuations() {
        assert!(matches!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--assignment",
                "asg_a",
                "--replace-queued",
                "--prompt",
                "new instruction",
            ])),
            Ok(Command::Wake {
                assignment_id: Some(id),
                replace_queued: true,
            prod_id: None,
                ..
            }) if id == "asg_a"
        ));

        assert_eq!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--replace-queued",
                "--prompt",
                "new instruction",
            ])),
            Err("--replace-queued requires --assignment".to_owned())
        );

        assert_eq!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--assignment",
                "asg_a",
                "--replace-queued",
                "--after-turn",
                "--prompt",
                "continue",
            ])),
            Err("--replace-queued cannot be combined with --predicate or --after-turn".to_owned())
        );
    }

    #[test]
    fn prod_id_is_a_sender_elected_prompt_scope() {
        assert!(matches!(
            parse(strings(&[
                "wake", "--session", "agent:holder", "--prod-id", "page",
                "--after", "1m", "--prompt", "revised"
            ])),
            Ok(Command::Wake { prod_id: Some(id), prompt, .. })
                if id == "page" && prompt == "revised"
        ));
        assert!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--prod-id",
                "",
                "--prompt",
                "missing id"
            ]))
            .is_err()
        );
        assert!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--prod-id",
                "   ",
                "--prompt",
                "blank id"
            ]))
            .is_err()
        );
        assert!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--prod-id",
                "page",
                "--when-fact",
                "done",
                "--fallback-after",
                "1h",
                "--prompt",
                "protected"
            ]))
            .is_err()
        );
    }

    #[test]
    fn parses_structured_dependency_and_after_turn_wakes() {
        let predicate = r#"{"conditions":[{"fact":"assignment.state","op":"eq","value":"closed"}],"bindings":{"assignmentId":"asg_r"},"resolverRef":{"kind":"assignment","id":"asg_r"},"necessity":"needs output","verificationRef":{"kind":"assignment","id":"asg_v"}}"#;

        assert_eq!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--assignment",
                "asg_a",
                "--predicate",
                predicate,
                "--fallback-after",
                "2h",
                "--prompt",
                "continue",
                "--as",
                "holder",
            ])),
            Ok(Command::Wake {
                identity: Identity::Role("holder".to_owned()),
                target: Target::Session("agent:holder".to_owned()),
                prompt: "continue".to_owned(),
                after_ms: Some("7200000".to_owned()),
                at: None,
                cron: None,
                condition_kind: None,
                condition_scope: None,
                predicate: Some(serde_json::from_str(predicate).unwrap()),
                assignment_id: Some("asg_a".to_owned()),
                after_turn: false,
                wait_reason: None,
                replace_queued: false,
                prod_id: None,
                idempotency_key: None,
                class: None,
            })
        );

        assert_eq!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--assignment",
                "asg_a",
                "--after-turn",
                "--prompt",
                "continue",
                "--as",
                "holder",
            ])),
            Ok(Command::Wake {
                identity: Identity::Role("holder".to_owned()),
                target: Target::Session("agent:holder".to_owned()),
                prompt: "continue".to_owned(),
                after_ms: None,
                at: None,
                cron: None,
                condition_kind: None,
                condition_scope: None,
                predicate: None,
                assignment_id: Some("asg_a".to_owned()),
                after_turn: true,
                wait_reason: None,
                replace_queued: false,
                prod_id: None,
                idempotency_key: None,
                class: None,
            })
        );

        assert_eq!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--assignment",
                "asg_a",
                "--predicate",
                "[]",
                "--fallback-after",
                "2h",
                "--prompt",
                "continue",
            ])),
            Err("--predicate must be a JSON object".to_owned())
        );

        // Malformed JSON keeps the parser's location for the person who typed it.
        assert_eq!(
            parse(strings(&[
                "wake",
                "--session",
                "agent:holder",
                "--assignment",
                "asg_a",
                "--predicate",
                r#"{"state":"#,
                "--fallback-after",
                "2h",
                "--prompt",
                "continue",
            ])),
            Err(
                "--predicate must be a JSON object: EOF while parsing a value at line 1 column 9"
                    .to_owned()
            )
        );
    }

    #[test]
    fn refuses_invalid_condition_wake_and_fact_shapes_with_specific_messages() {
        for (args, expected) in [
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-scope",
                    "app",
                    "--prompt",
                    "decide",
                ]),
                "--when-scope requires --when-fact",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-fact",
                    "build-finished",
                    "--prompt",
                    "decide",
                ]),
                "a condition wake requires a fallback (--fallback-after / --at)",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--fallback-after",
                    "5m",
                    "--prompt",
                    "decide",
                ]),
                "--fallback-after requires --when-fact",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-fact",
                    "build-finished",
                    "--after",
                    "1m",
                    "--fallback-after",
                    "5m",
                    "--prompt",
                    "decide",
                ]),
                "--after and --fallback-after are mutually exclusive",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-fact",
                    "build-finished",
                    "--fallback-after",
                    "5m",
                    "--at",
                    "123",
                    "--prompt",
                    "decide",
                ]),
                "--fallback-after and --at are mutually exclusive",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-fact",
                    "build-finished",
                    "--after",
                    "1m",
                    "--prompt",
                    "decide",
                ]),
                "--after cannot be used with --when-fact",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-fact",
                    "build-finished",
                    "--after",
                    "1m",
                    "--at",
                    "123",
                    "--prompt",
                    "decide",
                ]),
                "--after cannot be used with --when-fact",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-fact",
                    "build-finished",
                    "--at",
                    "123",
                ]),
                "--prompt is required (a wake must carry a prompt)",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-fact",
                    "",
                    "--at",
                    "123",
                    "--prompt",
                    "decide",
                ]),
                "--when-fact requires a non-empty kind",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--when-scope",
                    "",
                    "--prompt",
                    "decide",
                ]),
                "--when-scope requires a non-empty scope",
            ),
            (
                strings(&[
                    "wake",
                    "--role",
                    "owner",
                    "--fallback-after",
                    "",
                    "--prompt",
                    "decide",
                ]),
                "--fallback-after requires a non-empty duration",
            ),
            (
                strings(&["condition", "--as-process", "ci"]),
                "--kind is required (a condition fact requires a kind)",
            ),
        ] {
            assert_eq!(parse(args), Err(expected.to_owned()));
        }
    }

    #[test]
    fn coerces_and_serializes_numbers_like_javascript() {
        for (input, expected) in [
            ("+1", "1"),
            ("0x10", "16"),
            ("0b10", "2"),
            ("0o10", "8"),
            ("1.0", "1"),
            ("1e20", "100000000000000000000"),
            ("1e21", "1e+21"),
            ("1e-6", "0.000001"),
            ("1e-7", "1e-7"),
            ("Infinity", "null"),
            ("not-a-number", "null"),
            ("-0", "0"),
            ("\u{feff}1\u{feff}", "1"),
        ] {
            assert_eq!(js_number_json(number_coercion(input)), expected);
        }
    }

    #[test]
    fn permits_missing_and_rejects_multiple_identity() {
        assert_eq!(
            parse(strings(&["list"])),
            Ok(Command::List {
                identity: Identity::Session
            })
        );
        assert_eq!(
            parse(strings(&["list", "--as", "coder", "--as-user", "sample-user"])),
            Err("identity flags are mutually exclusive: pass exactly one of --as, --as-user, or --as-process".to_owned())
        );
    }

    #[test]
    fn requires_exactly_one_wake_target_and_session_only_retire() {
        for args in [
            strings(&["wake", "--prompt", "hello", "--as-user", "sample-user"]),
            strings(&[
                "wake",
                "--session",
                "s",
                "--role",
                "r",
                "--prompt",
                "hello",
                "--as-user",
                "sample-user",
            ]),
        ] {
            assert!(parse(args).unwrap_err().contains("exactly one of"));
        }
        for (args, expected) in [
            (
                strings(&["retire", "s", "--as-user", "sample-user"]),
                "usage: tightbeam retire --session <key> [--keep-open-descendants] [--acknowledge-loss] [--dry-run] [--key <idempotencyKey>]",
            ),
            (
                strings(&["retire", "--role", "r", "--as-user", "sample-user"]),
                "usage: tightbeam retire does not accept --role",
            ),
            (
                strings(&["retire", "--user", "u", "--as-user", "sample-user"]),
                "usage: tightbeam retire does not accept --user",
            ),
        ] {
            assert_eq!(parse(args), Err(expected.to_owned()));
        }
    }

    #[test]
    fn commitref_correction_requires_every_audit_and_proof_field() {
        let usage = "usage: tightbeam assignment-commitref-correct <assignmentId> --commit-refs <json> --evidence <artifactId> --reason <text> --key <idempotencyKey>";

        assert_eq!(
            parse(strings(&[
                "assignment-commitref-correct",
                "--as-user",
                "sample-user"
            ])),
            Err(usage.to_owned())
        );

        for missing in ["commit-refs", "evidence", "reason", "key"] {
            let mut args = vec![
                "assignment-commitref-correct",
                "asg_1",
                "--commit-refs",
                r#"[{"repo":"testhost:/repo","remote":"git@example/repo","ref":"refs/heads/main","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]"#,
                "--evidence",
                "art_1",
                "--reason",
                "historical backfill",
                "--key",
                "backfill-1",
                "--as-user",
                "sample-user",
            ];
            let flag = format!("--{missing}");
            let index = args.iter().position(|value| *value == flag).unwrap();
            args.drain(index..=index + 1);
            assert!(
                parse(strings(&args)).is_err(),
                "missing {missing} must refuse"
            );
        }

        assert!(matches!(
            parse(strings(&[
                "assignment-commitref-correct",
                "asg_1",
                "--commit-refs",
                r#"[{"repo":"testhost:/repo","remote":"git@example/repo","ref":"refs/heads/main","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]"#,
                "--evidence",
                "art_1",
                "--reason",
                "historical backfill",
                "--key",
                "backfill-1",
                "--as-user",
                "sample-user",
            ]))
            .unwrap(),
            Command::AssignmentCommitRefCorrect {
                assignment_id,
                evidence_artifact_id,
                reason,
                idempotency_key,
                commit_refs,
                ..
            } if assignment_id == "asg_1"
                && evidence_artifact_id == "art_1"
                && reason == "historical backfill"
                && idempotency_key == "backfill-1"
                && commit_refs.len() == 1
        ));
    }

    #[test]
    fn assignment_commands_reject_removed_and_unknown_options() {
        for (verb, target) in [("assign", "--session"), ("dispatch", "--holder")] {
            let mut base = vec![verb, target, "agent:worker", "--subject", "ship"];
            if verb == "dispatch" {
                base.extend(["--brief", "Ship it."]);
            }
            assert!(parse(strings(&base)).is_ok());
            for option in ["delegates-delivery", "unsupported-option"] {
                for value in [None, Some("true"), Some("false")] {
                    let flag = format!("--{option}");
                    let mut args = base.clone();
                    args.push(&flag);
                    if let Some(value) = value {
                        args.push(value);
                    }
                    assert_eq!(
                        parse(strings(&args)),
                        Err(format!(
                            "usage: tightbeam {verb} does not accept --{option}"
                        ))
                    );
                }
            }
        }
        assert!(!render_help(None).contains("--delegates-delivery"));
    }

    #[test]
    fn operator_rule_requires_one_answer_form() {
        for args in [
            strings(&["operator-rule", "dr_1"]),
            strings(&[
                "operator-rule",
                "dr_1",
                "--decision",
                "accept",
                "--response",
                "yes",
            ]),
        ] {
            assert_eq!(
                parse(args),
                Err("operator-rule requires exactly one of --decision or --response".to_owned())
            );
        }
    }

    #[test]
    fn decision_requests_catchup_validates_and_dispatches_the_page() {
        let args = ["decision-requests-catchup", "--as-user", "reader"];
        let command = parse(strings(&[
            args[0],
            args[1],
            args[2],
            "--limit",
            "25",
            "--cursor",
            r#"{"raisedAt":100,"requestId":"dr_example"}"#,
        ]))
        .unwrap();
        let request = crate::dispatch::build_request(&command).unwrap();
        let json: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
        assert_eq!(json["verb"], "decision-requests-catchup");
        assert_eq!(json["asUser"], "reader");
        assert_eq!(json["params"]["limit"], 25);
        assert_eq!(json["params"]["cursor"]["requestId"], "dr_example");

        for (flag, value) in [
            ("--limit", "0"),
            ("--limit", "101"),
            ("--cursor", "null"),
            (
                "--cursor",
                r#"{"raisedAt":100,"requestId":"", "other":"key"}"#,
            ),
        ] {
            assert!(parse(strings(&[args[0], args[1], args[2], flag, value])).is_err());
        }
        assert!(parse(strings(&[args[0]])).is_err());
    }

    #[test]
    fn decision_request_requires_one_exact_request_flag_and_closed_identity_flags() {
        let request_id = "dr_12345678-1234-4234-9234-123456789abc";

        assert_eq!(
            parse(strings(&[
                "decision-request",
                "--request",
                request_id,
                "--as",
                "reviewer",
            ])),
            Ok(Command::DecisionRequest {
                identity: Identity::Role("reviewer".to_owned()),
                request_id: request_id.to_owned(),
            })
        );

        for args in [
            strings(&["decision-request"]),
            strings(&["decision-request", request_id]),
            strings(&["decision-request", "--request", ""]),
            strings(&["decision-request", "--request", "dr_12345678"]),
            strings(&[
                "decision-request",
                "--request",
                request_id,
                "--request",
                "dr_87654321-4321-4321-8321-cba987654321",
            ]),
            strings(&[
                "decision-request",
                "--request",
                request_id,
                "--target",
                "main",
            ]),
        ] {
            assert_eq!(
                parse(args),
                Err("usage: tightbeam decision-request --request <decisionRequestId>".to_owned())
            );
        }
    }

    #[test]
    fn tombstone_requires_hash_and_nonempty_reason() {
        for argv in [
            vec!["artifact-content-tombstone"],
            vec!["artifact-content-tombstone", "hash"],
            vec!["artifact-content-tombstone", "hash", "--reason", ""],
            vec![
                "artifact-content-tombstone",
                "hash",
                "--reason",
                "unused",
                "extra",
            ],
        ] {
            assert!(parse(strings(&argv)).is_err());
        }
        assert!(matches!(
            parse(strings(&[
                "artifact-content-tombstone",
                "hash",
                "--reason",
                "unused"
            ])),
            Ok(Command::ArtifactContentTombstone { .. })
        ));
    }

    #[test]
    fn workspace_cleanup_status_and_retry_parse_with_owner_identity() {
        assert_eq!(
            parse(strings(&[
                "workspace-cleanup",
                "status",
                "--as-user",
                "owner"
            ])),
            Ok(Command::WorkspaceCleanup {
                identity: Identity::User("owner".to_owned()),
                action: "status".to_owned(),
                session_key: None,
                reason: None,
            })
        );
        assert_eq!(
            parse(strings(&[
                "workspace-cleanup",
                "retry",
                "--session",
                "retired-key"
            ])),
            Ok(Command::WorkspaceCleanup {
                identity: Identity::Session,
                action: "retry".to_owned(),
                session_key: Some("retired-key".to_owned()),
                reason: None,
            })
        );
        assert_eq!(
            parse(strings(&[
                "workspace-cleanup",
                "release",
                "--session",
                "retired-key",
                "--reason",
                "cleaned by hand from its rendered script",
                "--as-user",
                "owner"
            ])),
            Ok(Command::WorkspaceCleanup {
                identity: Identity::User("owner".to_owned()),
                action: "release".to_owned(),
                session_key: Some("retired-key".to_owned()),
                reason: Some("cleaned by hand from its rendered script".to_owned()),
            })
        );
        for values in [
            strings(&["workspace-cleanup", "retry"]),
            strings(&["workspace-cleanup", "retry", "--session"]),
            strings(&["workspace-cleanup", "unknown"]),
            strings(&["workspace-cleanup", "release", "--session", "retired-key"]),
            strings(&["workspace-cleanup", "release", "--reason", "done"]),
            strings(&[
                "workspace-cleanup",
                "release",
                "--session",
                "retired-key",
                "--reason",
            ]),
            strings(&[
                "workspace-cleanup",
                "retry",
                "--session",
                "retired-key",
                "--reason",
                "done",
            ]),
            strings(&["workspace-cleanup", "status", "--reason", "done"]),
        ] {
            assert_eq!(
                parse(values),
                Err("usage: tightbeam workspace-cleanup status [--session <key>] | retry --session <key> | release --session <key> --reason <text>".to_owned())
            );
        }
    }

    #[test]
    fn artifacts_accepts_only_work_item_and_session_filters() {
        assert!(
            parse(strings(&[
                "artifacts",
                "--work-item",
                "wi_1",
                "--session",
                "agent:writer:app",
                "--as-user",
                "sample-user",
            ]))
            .is_ok()
        );

        for unsupported in ["kind", "after", "before", "since", "from", "to"] {
            assert_eq!(
                parse(strings(&[
                    "artifacts",
                    &format!("--{unsupported}"),
                    "value",
                    "--as-user",
                    "sample-user",
                ])),
                Err(
                    "usage: tightbeam artifacts [--work-item <workItemId>] [--session <key>]"
                        .to_owned()
                )
            );
        }
    }

    #[test]
    fn work_item_icebox_requires_a_non_blank_reason() {
        for args in [
            strings(&["work-item-icebox", "wi_1"]),
            strings(&["work-item-icebox", "wi_1", "--reason", ""]),
            strings(&["work-item-icebox", "wi_1", "--reason", " \t "]),
        ] {
            assert_eq!(
                parse(args),
                Err("--reason is required and must be non-empty".to_owned())
            );
        }

        assert!(matches!(
            parse(strings(&[
                "work-item-icebox",
                "wi_1",
                "--reason",
                "waiting on a decision",
                "--as-user",
                "fixture-user",
            ])),
            Ok(Command::WorkItemIcebox {
                identity: Identity::User(user_id),
                work_item_id,
                reason,
            }) if user_id == "fixture-user"
                && work_item_id == "wi_1"
                && reason == "waiting on a decision"
        ));
    }

    #[test]
    fn work_item_handoff_requires_one_selector_owner_and_brief() {
        assert!(matches!(
            parse(strings(&[
                "work-item-handoff",
                "--work-item",
                "wi_1",
                "--delivery-owner",
                "agent:owner",
                "--brief",
                "Take delivery.",
            ])),
            Ok(Command::WorkItemHandoff {
                work_item_id: Some(work_item_id),
                title: None,
                delivery_owner,
                brief,
                ..
            }) if work_item_id == "wi_1"
                && delivery_owner == "agent:owner"
                && brief == "Take delivery."
        ));

        assert!(matches!(
            parse(strings(&[
                "work-item-handoff",
                "--title",
                "Ship",
                "--delivery-owner",
                "agent:owner",
                "--brief",
                "Take delivery.",
            ])),
            Ok(Command::WorkItemHandoff {
                work_item_id: None,
                title: Some(title),
                ..
            }) if title == "Ship"
        ));

        for args in [
            strings(&[
                "work-item-handoff",
                "--delivery-owner",
                "agent:owner",
                "--brief",
                "Take delivery.",
            ]),
            strings(&[
                "work-item-handoff",
                "--work-item",
                "wi_1",
                "--title",
                "Ship",
                "--delivery-owner",
                "agent:owner",
                "--brief",
                "Take delivery.",
            ]),
            strings(&[
                "work-item-handoff",
                "--title",
                "Ship",
                "--delivery-owner",
                "agent:owner",
            ]),
        ] {
            assert!(parse(args).is_err());
        }

        assert_eq!(
            parse(strings(&[
                "work-item-handoff",
                "--work-item",
                "wi_1",
                "--delivery-owner",
                "agent:owner",
                "--brief",
                "   ",
            ])),
            Err("--brief must be non-blank text".to_owned())
        );
    }

    #[test]
    fn restored_command_usage_rules_are_pinned() {
        assert!(
            parse(strings(&[
                "work-item-create",
                "--title",
                "x",
                "--spec-ref",
                "spec.md",
                "--as-user",
                "sample-user",
            ]))
            .unwrap_err()
            .contains("supplied together")
        );

        assert!(matches!(
            parse(strings(&[
                "work-item-update",
                "wi_1",
                "--spec-sha256",
                "abc",
                "--as-user",
                "sample-user",
            ])),
            Ok(Command::WorkItemUpdate {
                work_item_id,
                spec_ref_name: None,
                spec_ref_sha256: Some(sha),
                clear_spec_ref: false,
                ..
            }) if work_item_id == "wi_1" && sha == "abc"
        ));

        assert!(matches!(
            parse(strings(&[
                "work-item-update",
                "wi_1",
                "--title",
                "Retitled",
                "--spec-ref",
                "governing.md",
                "--spec-sha256",
                "abc",
                "--priority",
                "6",
                "--as-user",
                "sample-user",
            ])),
            Ok(Command::WorkItemUpdate {
                work_item_id,
                title: Some(title),
                spec_ref_name: Some(spec_ref_name),
                spec_ref_sha256: Some(sha),
                clear_spec_ref: false,
                priority: Some(priority),
                ..
            }) if work_item_id == "wi_1"
                && title == "Retitled"
                && spec_ref_name == "governing.md"
                && sha == "abc"
                && priority == "6"
        ));

        assert!(
            parse(strings(&[
                "work-item-update",
                "wi_1",
                "--clear-spec-ref",
                "--spec-ref",
                "spec.md",
                "--as-user",
                "sample-user",
            ]))
            .unwrap_err()
            .contains("conflicts")
        );

        assert!(
            parse(strings(&[
                "work-item-update",
                "wi_1",
                "--is-bug",
                "true",
                "--as-user",
                "sample-user",
            ]))
            .unwrap_err()
            .starts_with("usage: tightbeam work-item-update")
        );

        assert_eq!(
            parse(strings(&[
                "attest",
                "asg_1",
                "--kind",
                "verdict",
                "--as-user",
                "sample-user",
            ])),
            Err("--verdict is required when --kind is verdict".to_owned())
        );
        assert_eq!(
            parse(strings(&[
                "attest",
                "asg_1",
                "--kind",
                "progress",
                "--verdict",
                "reviewed",
                "--as-user",
                "sample-user",
            ])),
            Err("--verdict is only valid when --kind is verdict".to_owned())
        );
        assert_eq!(
            parse(strings(&["attest", "asg_1", "--kind", "cannot-proceed"])),
            Err("--note is required when --kind is cannot-proceed".to_owned())
        );
        assert!(
            parse(strings(&[
                "attest",
                "asg_1",
                "--kind",
                "cannot-proceed",
                "--note",
                "waiting",
                "--release-fact-kind",
                "ready",
            ]))
            .unwrap_err()
            .contains("must be supplied together")
        );
        assert!(
            parse(strings(&[
                "attest",
                "asg_1",
                "--kind",
                "progress",
                "--release-fact-kind",
                "ready",
                "--release-fact-scope",
                "asg_1",
                "--release-fact-principal-ref",
                "session:holder",
            ]))
            .unwrap_err()
            .contains("only valid when --kind is cannot-proceed")
        );
    }

    #[test]
    fn attest_evidence_requires_paired_revision_and_valid_memento_input() {
        assert_eq!(
            parse(strings(&[
                "attest",
                "asg_1",
                "--kind",
                "verdict",
                "--verdict",
                "verified",
                "--artifact",
                "art_1",
            ])),
            Err("--artifact and --sha256 must be supplied together".to_owned())
        );
        assert_eq!(
            parse(strings(&[
                "attest",
                "asg_1",
                "--kind",
                "progress",
                "--artifact",
                "art_1",
                "--sha256",
                "abc123",
            ])),
            Err("--artifact and --sha256 are only valid when --kind is verdict".to_owned())
        );
        assert_eq!(
            parse(strings(&[
                "attest",
                "asg_1",
                "--kind",
                "verdict",
                "--verdict",
                "verified",
                "--memento",
                "missing-equals",
            ])),
            Err("--memento requires <name>=<value>".to_owned())
        );
    }

    #[test]
    fn identity_edit_decodes_invalid_utf8_with_replacement_characters() {
        let skill_path = std::env::temp_dir().join(format!(
            "tightbeam_invalid_utf8_{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::write(&skill_path, [b'a', 0xff, b'b']).unwrap();
        let command = parse(vec![
            "identity".to_owned(),
            "edit".to_owned(),
            "coder".to_owned(),
            "--skill".to_owned(),
            "bytes".to_owned(),
            "--file".to_owned(),
            skill_path.display().to_string(),
            "--as-user".to_owned(),
            "sample-user".to_owned(),
        ])
        .unwrap();
        fs::remove_file(skill_path).unwrap();

        assert!(matches!(
            command,
            Command::IdentityEdit { content: Some(content), .. } if content == "a\u{fffd}b"
        ));
    }

    #[test]
    fn body_update_forms_are_disjoint_and_preserve_literal_values() {
        assert!(matches!(
            parse(strings(&["work-item-update", "wi_1", "--body", "alpha", "--as-user", "sample-user"])),
            Ok(Command::WorkItemUpdate { body: Some(body), clear_body: false, .. }) if body == "alpha"
        ));
        assert!(matches!(
            parse(strings(&[
                "--as",
                "coder",
                "work-item-update",
                "wi_1",
                "--body",
                "editable body",
            ])),
            Ok(Command::WorkItemUpdate {
                identity: Identity::Role(role),
                work_item_id,
                body: Some(body),
                clear_body: false,
                ..
            }) if role == "coder" && work_item_id == "wi_1" && body == "editable body"
        ));
        assert!(matches!(
            parse(strings(&["work-item-update", "wi_1", "--body", "", "--as-user", "sample-user"])),
            Ok(Command::WorkItemUpdate { body: Some(body), clear_body: false, .. }) if body.is_empty()
        ));
        assert!(matches!(
            parse(strings(&["work-item-update", "wi_1", "--body=", "--as-user", "sample-user"])),
            Ok(Command::WorkItemUpdate { body: Some(body), clear_body: false, .. }) if body.is_empty()
        ));
        assert!(matches!(
            parse(strings(&["work-item-update", "wi_1", "--body=--clear-body"])),
            Ok(Command::WorkItemUpdate { body: Some(body), clear_body: false, .. }) if body == "--clear-body"
        ));
        assert!(matches!(
            parse(strings(&["work-item-update", "wi_1", "--body=--body"])),
            Ok(Command::WorkItemUpdate { body: Some(body), clear_body: false, .. }) if body == "--body"
        ));
        assert!(matches!(
            parse(strings(&[
                "work-item-update",
                "wi_1",
                "--clear-body",
                "--as-user",
                "sample-user"
            ])),
            Ok(Command::WorkItemUpdate {
                body: None,
                clear_body: true,
                ..
            })
        ));
    }

    #[test]
    fn body_update_rejects_mixed_or_repeated_operations_before_dispatch() {
        let usage = "usage: tightbeam work-item-update <workItemId> (--body <text> | --body=<text> | --clear-body)";
        for args in [
            strings(&["work-item-update", "wi_1", "--body", "x", "--title", "bad"]),
            strings(&["work-item-update", "wi_1", "--body", "x", "--clear-body"]),
            strings(&["work-item-update", "wi_1", "--body", "x", "--body", "y"]),
            strings(&["work-item-update", "wi_1", "--body=x", "--body=y"]),
            strings(&[
                "work-item-update",
                "wi_1",
                "--body",
                "x",
                "--bogus",
                "value",
            ]),
            strings(&["work-item-update", "--body", "x"]),
        ] {
            assert_eq!(parse(args).unwrap_err(), usage);
        }

        for args in [
            strings(&["work-item-update", "wi_1", "--body"]),
            strings(&["work-item-update", "wi_1", "--body", "--clear-body"]),
            strings(&["work-item-update", "wi_1", "--clear-body", "--clear-body"]),
            strings(&[
                "work-item-update",
                "wi_1",
                "--body",
                "--as-user",
                "sample-user",
            ]),
            strings(&["work-item-update", "wi_1", "--clear-body", "--body=x"]),
        ] {
            assert_eq!(parse(args).unwrap_err(), usage);
        }

        let metadata_usage = "usage: tightbeam work-item-update <workItemId> [--title \"...\"] [--spec-ref <name>] [--spec-sha256 <hex>] [--clear-spec-ref] [--delivery-owner <sessionKey> | --clear-delivery-owner] [--priority <0..8>]";
        assert_eq!(
            parse(strings(&["work-item-update", "wi_1", "--title"])).unwrap_err(),
            metadata_usage
        );
        assert_eq!(
            parse(strings(&[
                "work-item-update",
                "wi_1",
                "--title",
                "--priority",
                "3"
            ]))
            .unwrap_err(),
            metadata_usage
        );
    }

    #[test]
    fn body_flag_tokenization_does_not_change_other_commands() {
        let inline = split_args(strings(&[
            "work-item-create",
            "--title",
            "x",
            "--name=value",
            "tail",
        ]));
        assert_eq!(inline.flags.get("name=value"), Some(&"tail".to_owned()));

        let clear = split_args(strings(&["work-item-get", "wi_1", "--clear-body", "next"]));
        assert_eq!(clear.flags.get("clear-body"), Some(&"next".to_owned()));

        let adjacent = split_args(strings(&[
            "work-item-get",
            "wi_1",
            "--first",
            "--second",
            "value",
        ]));
        assert_eq!(adjacent.flags.get("first"), Some(&"--second".to_owned()));
        assert!(!adjacent.flags.contains_key("second"));
        assert!(!adjacent.missing_values.contains("first"));

        let prefixed_note = split_args(strings(&["attest", "--note", "--see x"]));
        assert_eq!(prefixed_note.flags.get("note"), Some(&"--see x".to_owned()));
        assert!(!prefixed_note.missing_values.contains("note"));
    }

    #[test]
    fn work_item_update_metadata_consumes_prefixed_values() {
        let update = split_args(strings(&[
            "work-item-update",
            "wi_1",
            "--title",
            "--prefixed",
        ]));
        assert_eq!(update.flags.get("title"), Some(&"--prefixed".to_owned()));
        assert!(!update.flags.contains_key("prefixed"));
        assert!(!update.missing_values.contains("title"));
    }
    #[test]
    fn transcript_filters_accept_single_repeat_and_comma_roles() {
        for (roles, expected) in [
            (vec!["--role", "assistant"], vec!["assistant"]),
            (
                vec!["--role", "user", "--role", "assistant"],
                vec!["user", "assistant"],
            ),
            (vec!["--role", "user,assistant"], vec!["user", "assistant"]),
        ] {
            let mut argv = vec![
                "transcript",
                "--session",
                "session-key",
                "--format",
                "text",
                "--no-notices",
                "--since",
                "30m",
            ];
            argv.extend(roles);
            let command = parse(argv.into_iter().map(str::to_owned).collect()).unwrap();
            match command {
                Command::Transcript {
                    roles,
                    no_notices,
                    since,
                    text,
                    ..
                } => {
                    assert_eq!(roles, expected);
                    assert!(no_notices && text);
                    assert_eq!(since.as_deref(), Some("30m"));
                }
                _ => panic!("wrong command"),
            }
        }
        for flag in [vec!["--role", "bogus"], vec!["--format", "yaml"]] {
            let mut argv = vec!["transcript", "--session", "session-key"];
            argv.extend(flag);
            assert!(parse(argv.into_iter().map(str::to_owned).collect()).is_err());
        }
    }
}
