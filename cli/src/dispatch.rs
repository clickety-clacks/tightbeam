use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use base64::Engine;
use serde_json::Value;

use crate::attempt_diagnostic::command_context::CommandContext;

use crate::args::{AccountAction, Command, Identity, Target, ToplineSelection, TuneControl};
use crate::attempt_diagnostic::{
    Action, AttemptCause, AttemptRender, DiagnosticCode, DiagnosticOperation, EffectKind,
    EffectState, FailureDiagnostic, FailurePresentation, GatewayAccepted, ReceiptAvailability,
    TimeoutBudget,
};

pub(crate) const DEFAULT_GATEWAY_TIMEOUT: Duration = Duration::from_secs(300);
pub(crate) const GATEWAY_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone, Copy)]
pub(crate) enum GatewayBudget {
    Explicit(Option<Duration>),
    Default(Duration),
}

impl GatewayBudget {
    pub(crate) fn request(self) -> Option<Duration> {
        match self {
            Self::Explicit(timeout) => timeout,
            Self::Default(timeout) => Some(timeout),
        }
    }

    pub(crate) fn connect(self) -> Duration {
        match self {
            Self::Explicit(timeout) => timeout.unwrap_or(GATEWAY_CONNECT_TIMEOUT),
            Self::Default(timeout) => timeout.min(GATEWAY_CONNECT_TIMEOUT),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RequestSpec {
    pub path: &'static str,
    pub body_json: String,
    pub(crate) attempt_context: Option<CommandContext>,
    // I/O context only: never included in the diagnostic/receipt projection.
    pub(crate) receipt_base_override: Option<PathBuf>,
}

impl RequestSpec {
    fn with_attempt_context(mut self, context: Option<CommandContext>) -> Self {
        self.attempt_context = context;
        self
    }

    pub(crate) fn with_doctor_attempt(mut self, receipt_base: &Path) -> Self {
        self.attempt_context = Some(CommandContext::doctor_sentinels());
        self.receipt_base_override = Some(receipt_base.to_path_buf());
        self
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Endpoint {
    pub base: String,
    pub token: String,
    pub origin: Origin,
}

/// WHERE the endpoint came from, kept because it answers a question its VALUES cannot.
///
/// "Is this request aimed at the gateway running on this machine?" was answered by
/// comparing an endpoint's token to the local one -- so a deliberately remote `--url`
/// that happened to carry the same token was classified local, and an operator adding a
/// user to another org got a row inserted into this machine's database instead. Value
/// equality was never the question. An endpoint is local when it was RESOLVED from this
/// machine's own provisioning, and that is decided once, where the resolution happens,
/// and then carried rather than re-derived.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Origin {
    /// A `.tightbeam-session` file found walking up from the working directory.
    Session(PathBuf),
    /// `TIGHTBEAM_URL` and `TIGHTBEAM_TOKEN` named a gateway outright. Explicit, and
    /// therefore never this machine's own affair even when the two coincide.
    Named,
    /// This machine's provisioned `gateway.json`.
    Provisioned,
}

impl Endpoint {
    /// The session file this endpoint came from, for the callers that report it.
    pub fn session_file(&self) -> Option<&Path> {
        match &self.origin {
            Origin::Session(path) => Some(path),
            _ => None,
        }
    }
}

fn quoted(value: &str) -> String {
    serde_json::to_string(value).expect("strings are always JSON serializable")
}

fn identity_field(identity: &Identity) -> Option<String> {
    match identity {
        Identity::Role(value) => Some(format!("\"as\":{}", quoted(value))),
        Identity::User(value) => Some(format!("\"asUser\":{}", quoted(value))),
        Identity::Process(value) => Some(format!("\"asProcess\":{}", quoted(value))),
        Identity::Session => None,
    }
}

fn object(fields: Vec<String>) -> String {
    format!("{{{}}}", fields.join(","))
}

fn string_field(name: &str, value: &str) -> String {
    format!("\"{name}\":{}", quoted(value))
}

fn string_list_field(name: &str, values: &[String]) -> String {
    let encoded = serde_json::to_string(values).expect("string lists are JSON serializable");
    format!("\"{name}\":{encoded}")
}

fn append_mementos(fields: &mut Vec<String>, entries: &[(String, String)]) {
    if !entries.is_empty() {
        let values: Vec<_> = entries
            .iter()
            .map(|(name, value)| serde_json::json!({"name": name, "value": value}))
            .collect();
        fields.push(format!(
            "\"mementos\":{}",
            serde_json::to_string(&values).expect("mementos are JSON serializable")
        ));
    }
}

/// Roster filters, shared verbatim by `toplines` and `topline --under` — the
/// spec says "the same roster filters", so there is one builder, not two lists.
fn filter_params(filters: &crate::args::ToplineFilters) -> Vec<String> {
    let mut params = Vec::new();
    for (name, value) in [
        ("origin", &filters.origin),
        ("owner", &filters.owner),
        ("state", &filters.state),
        ("spec", &filters.spec),
        ("specSha", &filters.spec_sha),
        ("session", &filters.session),
    ] {
        if let Some(value) = value {
            params.push(string_field(name, value));
        }
    }
    if let Some(ms) = &filters.quiet_over_ms {
        params.push(format!("\"quietOver\":{ms}"));
    }
    params
}

fn params_field(fields: Vec<String>) -> String {
    format!("\"params\":{}", object(fields))
}

fn request(
    identity: &Identity,
    verb: &str,
    mut fields: Vec<String>,
    params: Vec<String>,
) -> RequestSpec {
    let mut body = identity_field(identity).into_iter().collect::<Vec<_>>();
    body.push(string_field("verb", verb));
    body.append(&mut fields);
    body.push(params_field(params));
    RequestSpec {
        attempt_context: None,
        receipt_base_override: None,
        path: "/agent/dispatch",
        body_json: object(body),
    }
}

/// One step of `identity apply --all`: a bounded number of sessions, resumed
/// from the cursor the previous step returned.
fn build_identity_apply_step_request(identity: &Identity, cursor: Option<&str>) -> RequestSpec {
    let mut params = vec![
        "\"all\":true".to_owned(),
        format!("\"limit\":{}", crate::identity_apply::STEP_LIMIT),
    ];
    if let Some(cursor) = cursor {
        params.push(string_field("cursor", cursor));
    }
    request(identity, "identity-apply", vec![], params)
}

pub(crate) fn facts_read_request(
    identity: &Identity,
    kind: &str,
    scope: Option<&str>,
) -> RequestSpec {
    let mut params = vec![string_field("kind", kind)];
    if let Some(scope) = scope {
        params.push(string_field("scope", scope));
    }
    request(identity, "facts-read", vec![], params)
}

/// Build the dispatch request without performing discovery or network I/O.
pub fn build_request(command: &Command) -> Result<RequestSpec, String> {
    let context = CommandContext::for_command(command);
    build_unobserved_request(command).map(|request| request.with_attempt_context(context))
}

fn build_unobserved_request(command: &Command) -> Result<RequestSpec, String> {
    match command {
        Command::Help
        | Command::CommandHelp(_)
        | Command::IdentityCurrent
        | Command::Doctor { .. }
        | Command::GithubAuthCheck { .. }
        | Command::UpdateClients { .. }
        | Command::Assimilate(_)
        | Command::SessionConnect { .. }
        | Command::DecisionWatch { .. }
        | Command::Capacity { .. } => {
            Err("command does not dispatch through /agent/dispatch".to_owned())
        }
        Command::Accounts {
            identity, action, ..
        } => {
            let (action, account, label) = match action {
                AccountAction::Use(account) => ("use", account, None),
                AccountAction::Rename { account, label } => ("rename", account, Some(label)),
                AccountAction::Enable(account) => ("enable", account, None),
                AccountAction::Disable(account) => ("disable", account, None),
                AccountAction::Remove(account) => ("remove", account, None),
                AccountAction::Verify(account) => ("verify", account, None),
                AccountAction::List | AccountAction::Show(_) => {
                    return Err("account reads use REST".into());
                }
            };
            let mut params = vec![
                string_field("action", action),
                string_field("accountId", account),
            ];
            if let Some(label) = label {
                params.push(string_field("label", label));
            }
            Ok(request(identity, "accounts", vec![], params))
        }
        Command::Wake {
            identity,
            target,
            prompt,
            after_ms,
            at,
            cron,
            condition_kind,
            condition_scope,
            predicate,
            assignment_id,
            after_turn,
            wait_reason,
            replace_queued,
            prod_id,
            idempotency_key,
            class,
        } => {
            let target = match target {
                Target::Session(value) => string_field("sessionKey", value),
                Target::Role(value) => string_field("role", value),
                Target::User(value) => string_field("userId", value),
            };
            let mut params = vec![string_field("prompt", prompt)];
            if let Some(value) = after_ms {
                params.push(format!("\"afterMs\":{value}"));
            }
            if let Some(value) = at {
                params.push(format!("\"at\":{value}"));
            }
            if let Some(value) = predicate {
                params.push(format!(
                    "\"predicate\":{}",
                    serde_json::to_string(value).expect("predicate is JSON serializable")
                ));
            }
            if let Some(value) = assignment_id {
                params.push(string_field("assignmentId", value));
            }
            if *after_turn {
                params.push("\"afterTurn\":true".to_owned());
            }
            if *replace_queued {
                params.push("\"replaceQueued\":true".to_owned());
            }
            if let Some(value) = prod_id {
                params.push(string_field("prodId", value));
            }
            for (name, value) in [
                ("cron", cron),
                ("conditionKind", condition_kind),
                ("conditionScope", condition_scope),
                ("waitReason", wait_reason),
                ("idempotencyKey", idempotency_key),
                ("class", class),
            ] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }
            Ok(request(identity, "wake", vec![target], params))
        }
        Command::Condition {
            identity,
            kind,
            scope,
            idempotency_key,
            payload,
        } => {
            let mut params = vec![string_field("kind", kind)];
            if let Some(encoded) = payload {
                let value: Value = serde_json::from_str(encoded)
                    .map_err(|error| format!("--payload requires a JSON object: {error}"))?;
                if !value.is_object() {
                    return Err("--payload requires a JSON object".to_owned());
                }
                params.push(format!("\"payload\":{}", value));
            }
            for (name, value) in [("scope", scope), ("idempotencyKey", idempotency_key)] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }
            Ok(request(identity, "condition", vec![], params))
        }
        Command::FactGet {
            identity,
            kind,
            scope,
        } => Ok(facts_read_request(identity, kind, scope.as_deref())),
        Command::FactDemand { identity, prefixes } => Ok(request(
            identity,
            "fact-demand",
            vec![],
            vec![format!(
                "\"kindPrefixes\":{}",
                serde_json::to_string(prefixes).unwrap()
            )],
        )),
        Command::FactProducerClaim {
            identity,
            producer,
            kinds,
            live_for_ms,
        } => Ok(request(
            identity,
            "fact-producer-claim",
            vec![],
            vec![
                string_field("producer", producer),
                format!("\"kinds\":{}", serde_json::to_string(kinds).unwrap()),
                format!("\"liveForMs\":{live_for_ms}"),
            ],
        )),
        Command::FactProducers { identity } => {
            Ok(request(identity, "fact-producers", vec![], vec![]))
        }
        Command::HarnessHealthObserveOther {
            identity,
            harness,
            host,
            source_session,
            description,
            evidence_mode,
            observed_state,
            exact_error,
            exact_probe,
            output_digest,
            recovery_condition,
            not_known_class,
            observed_at,
            valid_until,
            world_status,
            redaction_confirmed,
            idempotency_key,
            correlation_id,
        } => {
            let mut params = vec![
                string_field("harness", harness),
                string_field("host", host),
                string_field("sourceSessionKey", source_session),
                string_field("description", description),
                string_field("evidenceMode", evidence_mode),
                string_field("observedState", observed_state),
                string_field("exactProbe", exact_probe),
                string_field("recoveryCondition", recovery_condition),
                string_field("notKnownClassReason", not_known_class),
                format!("\"validUntil\":{valid_until}"),
                string_field("worldStatus", world_status),
                format!("\"redactionConfirmed\":{redaction_confirmed}"),
                string_field("idempotencyKey", idempotency_key),
            ];
            for (name, value) in [
                ("exactObservedError", exact_error),
                ("outputDigest", output_digest),
                ("correlationId", correlation_id),
            ] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }
            if let Some(value) = observed_at {
                params.push(format!("\"observedAt\":{value}"));
            }
            Ok(request(
                identity,
                "harness-health-observe-other",
                vec![],
                params,
            ))
        }
        Command::HarnessHealthResolveOther {
            identity,
            harness,
            host,
            incident_id,
            observed_state,
            exact_probe,
            output_digest,
            recovery_condition_digest,
            cause,
            observed_at,
            accepted_at,
            idempotency_key,
            session_key,
            correlation_id,
        } => {
            let mut params = vec![
                string_field("harness", harness),
                string_field("host", host),
                string_field("observedState", observed_state),
                string_field("exactProbe", exact_probe),
                string_field("outputDigest", output_digest),
                string_field("recoveryConditionDigest", recovery_condition_digest),
                string_field("cause", cause),
                string_field("idempotencyKey", idempotency_key),
                "\"recoverySatisfied\":true".to_owned(),
                "\"worldStatus\":\"PROVEN\"".to_owned(),
                "\"redactionConfirmed\":true".to_owned(),
            ];
            for (name, value) in [
                ("incidentId", incident_id),
                ("sessionKey", session_key),
                ("correlationId", correlation_id),
            ] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }
            if let Some(value) = observed_at {
                params.push(format!("\"observedAt\":{value}"));
            }
            if let Some(value) = accepted_at {
                params.push(format!("\"acceptedAt\":{value}"));
            }
            Ok(request(
                identity,
                "harness-health-resolve-other",
                vec![],
                params,
            ))
        }
        Command::HarnessHealthReviewOther {
            identity,
            incident_id,
            outcome,
            named_class,
            cause,
            idempotency_key,
        } => {
            let mut params = vec![
                string_field("incidentId", incident_id),
                string_field("outcome", outcome),
            ];
            if let Some(value) = named_class {
                params.push(string_field("namedClass", value));
            }
            params.push(string_field("cause", cause));
            params.push(string_field("idempotencyKey", idempotency_key));
            Ok(request(
                identity,
                "harness-health-review-other",
                vec![],
                params,
            ))
        }
        Command::HarnessHealthClosePromotion {
            identity,
            promotion_id,
            named_class,
            spec_artifact_id,
            spec_ref,
            spec_sha256,
            review_artifact_id,
            review_attest_id,
            review_assignment_id,
            candidate_commit,
            idempotency_key,
        } => {
            let mut params = vec![
                string_field("promotionId", promotion_id),
                string_field("namedClass", named_class),
                string_field("specArtifactId", spec_artifact_id),
                string_field("reviewArtifactId", review_artifact_id),
                string_field("reviewAttestId", review_attest_id),
                string_field("candidateCommit", candidate_commit),
                string_field("reviewAssignmentId", review_assignment_id),
                string_field("idempotencyKey", idempotency_key),
            ];

            for (name, value) in [("specRef", spec_ref), ("specSha256", spec_sha256)] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }

            Ok(request(
                identity,
                "harness-health-close-promotion",
                vec![],
                params,
            ))
        }
        Command::HarnessHealthEvidenceOther {
            identity,
            incident_id,
        } => Ok(request(
            identity,
            "harness-health-evidence-other",
            vec![],
            vec![string_field("incidentId", incident_id)],
        )),
        Command::HarnessHealthRetry {
            identity,
            incident_id,
        } => Ok(request(
            identity,
            "harness-health-retry",
            vec![],
            vec![string_field("incidentId", incident_id)],
        )),
        Command::ArtifactContentTombstone {
            identity,
            sha256,
            reason,
        } => Ok(request(
            identity,
            "artifact-content-tombstone",
            vec![],
            vec![
                string_field("sha256", sha256),
                string_field("reason", reason),
            ],
        )),
        Command::ArtifactContentFetch {
            identity,
            artifact_id,
        } => Ok(request(
            identity,
            "artifact-content-fetch",
            vec![],
            vec![string_field("artifactId", artifact_id)],
        )),
        Command::WorkspaceCleanup {
            identity,
            action,
            session_key,
        } => {
            let mut params = vec![string_field("action", action)];
            if let Some(session_key) = session_key {
                params.push(string_field("sessionKey", session_key));
            }
            Ok(request(identity, "workspace-cleanup", vec![], params))
        }
        Command::ArtifactRecord {
            identity,
            kind,
            title,
            origin_path,
            description,
            work_item_id,
            content_sha256,
            content_base64,
            produced_by_assignment_id,
            allow_unpinned,
        } => {
            let mut params = vec![
                string_field("kind", kind),
                string_field("title", title),
                string_field("originPath", origin_path),
            ];
            for (name, value) in [
                ("description", description),
                ("workItemId", work_item_id),
                ("contentSha256", content_sha256),
                ("contentBase64", content_base64),
                ("producedByAssignmentId", produced_by_assignment_id),
            ] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }
            if *allow_unpinned {
                params.push("\"allowUnpinned\":true".to_owned());
            }
            Ok(request(identity, "artifact-record", vec![], params))
        }
        Command::ArtifactContentPromote {
            identity,
            artifact_id,
        } => Ok(request(
            identity,
            "artifact-content-promote",
            vec![],
            vec![string_field("artifactId", artifact_id)],
        )),
        Command::ArtifactContentCapacity { identity } => Ok(request(
            identity,
            "artifact-content-capacity",
            vec![],
            vec![],
        )),
        Command::Artifacts {
            identity,
            work_item_id,
            session_key,
        } => {
            let mut params = Vec::new();
            for (name, value) in [("workItemId", work_item_id), ("sessionKey", session_key)] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }
            Ok(request(identity, "artifacts", vec![], params))
        }
        Command::PeopleMessage { verb, params } => Ok(RequestSpec {
            attempt_context: None,
            receipt_base_override: None,
            path: "/agent/dispatch",
            body_json: serde_json::json!({ "verb": verb, "params": params }).to_string(),
        }),
        Command::HarklightSend {
            identity,
            session,
            sender_id,
            title,
            message_type,
            message_kind,
            importance,
            stake,
            by_when,
            reply,
            body,
            choices,
            choice_groups,
            files,
            answer_ui,
            vendor_session_id,
            supersedes,
            decision_request_id,
            filing_wake_id,
            progress,
            progress_stage,
            progress_note,
            account,
        } => {
            let mut params = vec![
                format!(
                    "\"supersedes\":{}",
                    serde_json::to_string(supersedes).expect("message IDs are JSON serializable")
                ),
                string_field("harklightSession", session),
                string_field("senderId", sender_id),
                string_field("title", title),
                string_field("messageType", message_type),
                format!("\"reply\":{}", reply),
                format!(
                    "\"choices\":{}",
                    serde_json::to_string(choices).expect("choices are JSON serializable")
                ),
                format!(
                    "\"files\":{}",
                    serde_json::to_string(files).expect("files are JSON serializable")
                ),
            ];
            if let Some(value) = body {
                params.push(string_field("body", value));
            }
            if let Some(value) = answer_ui {
                params.push(string_field("answerUi", value));
            }
            if let Some(value) = choice_groups {
                params.push(format!("\"choiceGroups\":{value}"));
            }
            if let Some(value) = vendor_session_id {
                params.push(string_field("vendorSessionId", value));
            }
            if let Some(value) = message_kind {
                params.push(string_field("messageKind", value));
            }
            if let Some(value) = importance {
                params.push(string_field("importance", value));
            }
            if let Some(value) = stake {
                params.push(string_field("stake", value));
            }
            if let Some(value) = by_when {
                params.push(string_field("byWhen", value));
            }
            if let Some(value) = decision_request_id {
                params.push(string_field("decisionRequestId", value));
            }
            if let Some(value) = filing_wake_id {
                params.push(string_field("filingWakeId", value));
            }
            if let Some(value) = progress {
                params.push(format!("\"progress\":{value}"));
            }
            if let Some(value) = progress_stage {
                params.push(string_field("progressStage", value));
            }
            if let Some(value) = progress_note {
                params.push(string_field("progressNote", value));
            }
            if let Some(value) = account {
                params.push(string_field("account", value));
            }
            Ok(request(identity, "harklight-send", vec![], params))
        }
        Command::HarklightProgress {
            identity,
            message,
            percent,
            stage,
            note,
        } => {
            let mut params = vec![
                string_field("messageId", message),
                format!("\"percent\":{percent}"),
                string_field("stage", stage),
            ];
            if let Some(value) = note {
                params.push(string_field("note", value));
            }
            Ok(request(identity, "harklight-progress", vec![], params))
        }
        Command::HarklightRevise {
            identity,
            message,
            base_revision,
            title,
            body,
            choices,
            clear_choices,
            session,
            in_reply_to,
        } => {
            let mut params = vec![
                string_field("messageId", message),
                string_field("title", title),
                format!("\"baseRevision\":{base_revision}"),
                format!("\"clearChoices\":{clear_choices}"),
                format!(
                    "\"choices\":{}",
                    serde_json::to_string(choices).expect("choices are JSON serializable")
                ),
            ];
            if let Some(body) = body {
                params.push(string_field("body", body));
            }
            if let Some(session) = session {
                params.push(string_field("handle", session));
            }
            if let Some(entry) = in_reply_to {
                params.push(string_field("inReplyTo", entry));
            }
            Ok(request(identity, "harklight-revise", vec![], params))
        }
        Command::HarklightRetract {
            identity,
            message,
            session,
            in_reply_to,
        } => {
            let mut params = vec![string_field("messageId", message)];
            if let Some(session) = session {
                params.push(string_field("handle", session));
            }
            if let Some(entry) = in_reply_to {
                params.push(string_field("inReplyTo", entry));
            }
            Ok(request(identity, "harklight-retract", vec![], params))
        }
        Command::HarklightSettle {
            identity,
            message,
            op_id,
        } => {
            let mut params = Vec::new();
            if let Some(message) = message {
                params.push(string_field("messageId", message));
            }
            if let Some(op_id) = op_id {
                params.push(string_field("opId", op_id));
            }
            Ok(request(identity, "harklight-settle", vec![], params))
        }
        Command::HarklightListenerRestore { identity, handle } => Ok(request(
            identity,
            "harklight-listener-restore",
            vec![],
            vec![string_field("handle", handle)],
        )),
        Command::HarklightRead { identity, handle } => Ok(request(
            identity,
            "harklight-read",
            vec![],
            vec![string_field("handle", handle)],
        )),
        Command::HarklightAck {
            identity,
            handle,
            event,
        } => Ok(request(
            identity,
            "harklight-ack",
            vec![],
            vec![
                string_field("handle", handle),
                string_field("eventId", event),
            ],
        )),
        Command::HarklightReply {
            identity,
            handle,
            request: request_id,
            in_reply_to,
            body,
            op_id,
        } => {
            let mut params = vec![
                string_field("handle", handle),
                string_field("requestId", request_id),
                string_field("inReplyTo", in_reply_to),
                string_field("body", body),
            ];
            if let Some(op_id) = op_id {
                params.push(string_field("opId", op_id));
            }
            Ok(request(identity, "harklight-reply", vec![], params))
        }
        Command::HarklightResult {
            identity,
            handle,
            request: request_id,
            in_reply_to,
            status,
            op_id,
        } => {
            let mut params = vec![
                string_field("handle", handle),
                string_field("requestId", request_id),
                string_field("inReplyTo", in_reply_to),
                string_field("status", status),
            ];
            if let Some(op_id) = op_id {
                params.push(string_field("opId", op_id));
            }
            Ok(request(identity, "harklight-result", vec![], params))
        }
        Command::HarklightFollow {
            identity,
            message,
            handle,
        } => {
            let selector = match (message, handle) {
                (Some(message), None) => string_field("messageId", message),
                (None, Some(handle)) => string_field("handle", handle),
                _ => unreachable!("the parser requires exactly one Harklight follow selector"),
            };
            Ok(request(
                identity,
                "harklight-follow",
                vec![],
                vec![selector],
            ))
        }
        Command::HarklightRetry {
            identity,
            all,
            message,
            handle,
        } => {
            let params = match (all, message, handle) {
                (true, None, None) => vec!["\"all\":true".to_owned()],
                (false, Some(message), None) => vec![string_field("messageId", message)],
                (false, None, Some(handle)) => vec![string_field("handle", handle)],
                _ => unreachable!("the parser requires exactly one Harklight retry selector"),
            };
            Ok(request(identity, "harklight-retry", vec![], params))
        }
        Command::Described {
            identity,
            verb,
            params,
        } => Ok(request(
            identity,
            verb,
            vec![],
            params
                .iter()
                .map(|(wire, value)| format!("{}:{value}", quoted(wire)))
                .collect(),
        )),
        // Not a verb and not on /agent/dispatch: it changes no domain state, it
        // tells the gateway to look at this session's running turn NOW, while the
        // command it observed has not run yet.
        Command::ToolCallObserved => Ok(RequestSpec {
            attempt_context: None,
            receipt_base_override: None,
            path: "/agent/tool-call-observed",
            body_json: "{}".to_owned(),
        }),
        Command::SessionDiagnose {
            identity,
            session_key,
        } => {
            let mut fields = Vec::new();
            if let Some(field) = identity_field(identity) {
                fields.push(field);
            }
            fields.push(string_field("sessionKey", session_key));
            Ok(RequestSpec {
                attempt_context: None,
                receipt_base_override: None,
                path: "/agent/session-diagnose",
                body_json: object(fields),
            })
        }
        Command::Spawn {
            identity,
            owner_user_id,
            display_name,
            idempotency_key,
            archetype,
            harness,
            model,
            effort,
            context,
            handle,
            host,
            work_item_id,
        } => {
            let mut params = vec![
                string_field("displayName", display_name),
                string_field("idempotencyKey", idempotency_key),
            ];
            // One pass, original field order. A model field NAMED but empty
            // crosses as JSON null; omitted stays omitted, because inheritance
            // on the far side depends on telling those apart. The other fields
            // have no meaningful empty value, so they lift into the same shape.
            for (name, value) in [
                ("ownerUserId", owner_user_id.clone().map(Some)),
                ("archetype", archetype.clone().map(Some)),
                ("harness", harness.clone().map(Some)),
                ("model", model.clone()),
                ("effort", effort.clone()),
                ("context", context.clone()),
                ("handle", handle.clone().map(Some)),
                ("host", host.clone().map(Some)),
                ("workItemId", work_item_id.clone().map(Some)),
            ] {
                match value {
                    Some(Some(value)) => params.push(string_field(name, &value)),
                    Some(None) => params.push(format!("\"{name}\":null")),
                    None => {}
                }
            }
            Ok(request(identity, "spawn", vec![], params))
        }
        Command::List { identity } => Ok(request(identity, "inspect", vec![], vec![])),
        Command::RoleBind {
            identity,
            role,
            session_key,
        } => Ok(request(
            identity,
            "role-bind",
            vec![],
            vec![
                string_field("name", role),
                string_field("sessionKey", session_key),
            ],
        )),
        Command::Retire {
            identity,
            session_key,
            idempotency_key,
            keep_open_descendants,
            acknowledge_loss,
            dry_run,
        } => {
            let mut params = Vec::new();
            if let Some(value) = idempotency_key.as_ref() {
                params.push(string_field("idempotencyKey", value));
            }
            if *keep_open_descendants {
                params.push("\"keepOpenDescendants\":true".to_owned());
            }
            if *acknowledge_loss {
                params.push("\"acknowledgeLoss\":true".to_owned());
            }
            if *dry_run {
                params.push("\"dryRun\":true".to_owned());
            }
            Ok(request(
                identity,
                "retire",
                vec![string_field("sessionKey", session_key)],
                params,
            ))
        }
        Command::RetireWithdraw {
            identity,
            session_key,
            reason,
        } => Ok(request(
            identity,
            "retire-withdraw",
            vec![string_field("sessionKey", session_key)],
            vec![string_field("reason", reason)],
        )),
        Command::SessionReparent {
            identity,
            session_key,
            parent_session_key,
            assignment_id,
            idempotency_key,
        } => Ok(request(identity, "session-reparent", vec![], {
            let mut params = vec![
                string_field("sessionKey", session_key),
                string_field("parentSessionKey", parent_session_key),
            ];
            if let Some(assignment_id) = assignment_id {
                params.push(string_field("assignmentId", assignment_id));
            }
            params.push(string_field("idempotencyKey", idempotency_key));
            params
        })),
        Command::SessionCustodyTransfer {
            identity,
            from_session_key,
            to_session_key,
            parent_session_key,
            idempotency_key,
        } => {
            let mut params = vec![
                string_field("fromSessionKey", from_session_key),
                string_field("toSessionKey", to_session_key),
            ];
            if let Some(parent_session_key) = parent_session_key {
                params.push(string_field("parentSessionKey", parent_session_key));
            }
            params.push(string_field("idempotencyKey", idempotency_key));
            Ok(request(
                identity,
                "session-custody-transfer",
                vec![],
                params,
            ))
        }
        Command::SessionPoSet {
            identity,
            session_key,
            po_role,
            idempotency_key,
        } => Ok(request(
            identity,
            "session-po-set",
            vec![],
            vec![
                string_field("sessionKey", session_key),
                string_field("poRole", po_role),
                string_field("idempotencyKey", idempotency_key),
            ],
        )),
        Command::SessionRename {
            identity,
            session_key,
            display_name,
        } => Ok(request(
            identity,
            "tune",
            vec![string_field("sessionKey", session_key)],
            vec![
                string_field("setting", "rename"),
                string_field("displayName", display_name),
            ],
        )),
        Command::Tune {
            identity,
            session_key,
            control,
        } => {
            let params = match control {
                TuneControl::Harness {
                    harness,
                    model,
                    effort,
                    context,
                } => tune_model_params(
                    "set_harness",
                    Some(harness),
                    model.as_ref(),
                    effort,
                    context,
                ),
                TuneControl::Model {
                    model,
                    effort,
                    context,
                } => tune_model_params("set_model", None, Some(model), effort, context),
                TuneControl::Effort(effort) => vec![
                    string_field("setting", "set_reasoning"),
                    string_field("reasoningLevel", effort),
                ],
                TuneControl::Fast(value) => vec![
                    string_field("setting", "set_fast_mode"),
                    string_field("fastMode", value),
                ],
                TuneControl::Host(host) => vec![
                    string_field("setting", "set_host"),
                    string_field("host", host),
                ],
            };
            Ok(request(
                identity,
                "tune",
                vec![string_field("sessionKey", session_key)],
                params,
            ))
        }
        Command::Assign {
            identity,
            mementos,
            subject,
            target,
            idempotency_key,
            work_item_id,
            owner_user_id,
            reviews,
            effect_kind,
            files,
            succeeds,
            parent_assignment,
        } => {
            let target = match target {
                Target::Session(value) => string_field("sessionKey", value),
                Target::Role(value) => string_field("role", value),
                Target::User(_) => unreachable!("assign has no user target"),
            };
            let mut params = vec![string_field("subject", subject)];
            if let Some(value) = idempotency_key {
                params.push(string_field("idempotencyKey", value));
            }
            if let Some(value) = owner_user_id {
                params.push(string_field("ownerUserId", value));
            }
            if let Some(value) = work_item_id {
                params.push(string_field("workItemId", value));
            }
            if let Some(value) = reviews {
                params.push(string_field("reviews", value));
            }
            if let Some(value) = effect_kind {
                params.push(string_field("effectKind", value));
            }
            if let Some(value) = files {
                params.push(format!(
                    "\"files\":{}",
                    serde_json::to_string(value).expect("strings are JSON serializable")
                ));
            }
            if let Some(value) = succeeds {
                params.push(string_field("succeedsAssignmentId", value));
            }
            if let Some(value) = parent_assignment {
                params.push(string_field("parentAssignmentId", value));
            }
            append_mementos(&mut params, mementos);
            Ok(request(identity, "assign", vec![target], params))
        }
        Command::Dispatch {
            identity,
            mementos,
            subject,
            holder,
            work_item_id,
            owner_user_id,
            effect_kind,
            workdir_root,
            brief,
            idempotency_key,
            succeeds,
            parent_assignment,
        } => {
            let mut params = vec![
                string_field("subject", subject),
                string_field("brief", brief),
            ];
            if let Some(value) = owner_user_id {
                params.push(string_field("ownerUserId", value));
            }
            if let Some(value) = work_item_id {
                params.push(string_field("workItemId", value));
            }
            if let Some(value) = effect_kind {
                params.push(string_field("effectKind", value));
            }
            if let Some(value) = workdir_root {
                params.push(string_field("workdirRoot", value));
            }
            if let Some(value) = idempotency_key {
                params.push(string_field("idempotencyKey", value));
            }
            if let Some(value) = succeeds {
                params.push(string_field("succeedsAssignmentId", value));
            }
            if let Some(value) = parent_assignment {
                params.push(string_field("parentAssignmentId", value));
            }
            append_mementos(&mut params, mementos);
            Ok(request(
                identity,
                "dispatch",
                vec![string_field("sessionKey", holder)],
                params,
            ))
        }
        Command::Ask {
            identity,
            target,
            question,
            assignment_id,
        } => {
            let target = match target {
                Target::Session(value) => string_field("sessionKey", value),
                Target::Role(value) => string_field("role", value),
                Target::User(value) => string_field("userId", value),
            };
            let mut params = vec![string_field("question", question)];
            if let Some(value) = assignment_id {
                params.push(string_field("assignmentId", value));
            }
            Ok(request(identity, "ask", vec![target], params))
        }
        Command::Answer {
            identity,
            request_id,
            answer,
        } => Ok(request(
            identity,
            "answer",
            vec![],
            vec![
                string_field("request", request_id),
                string_field("answer", answer),
            ],
        )),
        Command::Return {
            identity,
            request_id,
            reason,
        } => Ok(request(
            identity,
            "return",
            vec![],
            vec![
                string_field("request", request_id),
                string_field("reason", reason),
            ],
        )),
        Command::OperatorAsk {
            identity,
            question,
            note,
            options,
            project,
            assignment_id,
            work_item_id,
            deadline_ms,
            supersedes,
        } => {
            let mut params = vec![string_field("question", question)];
            if let Some(value) = note {
                params.push(string_field("note", value));
            }
            if let Some(labels) = options {
                let options = labels
                    .iter()
                    .map(|label| serde_json::json!({"label": label}))
                    .collect::<Vec<_>>();
                params.push(format!(
                    "\"options\":{}",
                    serde_json::to_string(&options).expect("operator option labels serialize")
                ));
            }
            if let Some(value) = project {
                params.push(string_field("project", value));
            }
            // assignment_id and work_item_id are the names rule facts read.
            if let Some(value) = assignment_id {
                params.push(string_field("assignment_id", value));
            }
            if let Some(value) = work_item_id {
                params.push(string_field("work_item_id", value));
            }
            if let Some(value) = deadline_ms {
                params.push(format!("\"deadline\":{value}"));
            }
            if let Some(value) = supersedes {
                params.push(string_field("supersedes", value));
            }
            Ok(request(identity, "operator-ask", vec![], params))
        }
        Command::SavedRuleSet {
            identity,
            role,
            file,
        } => {
            let toml =
                fs::read_to_string(file).map_err(|error| format!("cannot read {file}: {error}"))?;
            Ok(request(
                identity,
                "rule-set",
                vec![],
                vec![string_field("role", role), string_field("toml", &toml)],
            ))
        }
        Command::SavedRuleWithdraw {
            identity,
            role,
            name,
        } => Ok(request(
            identity,
            "rule-withdraw",
            vec![],
            vec![string_field("role", role), string_field("name", name)],
        )),
        Command::SavedRuleShow {
            identity,
            role,
            session,
        } => {
            let mut params = Vec::new();
            if let Some(role) = role {
                params.push(string_field("role", role));
            }
            if let Some(session) = session {
                params.push(string_field("sessionKey", session));
            }
            Ok(request(identity, "rule-show", vec![], params))
        }
        Command::OperatorRule {
            identity,
            request_id,
            decision,
            response,
            rationale,
            harklight_message,
            harklight_revision,
            harklight_answered_at,
        } => {
            let mut params = vec![string_field("request", request_id)];
            if let Some(value) = decision {
                params.push(string_field("decision", value));
            }
            if let Some(value) = response {
                params.push(string_field("response", value));
            }
            if let Some(value) = rationale {
                params.push(string_field("rationale", value));
            }
            if let Some(value) = harklight_message {
                params.push(string_field("harklightMessage", value));
            }
            if let Some(value) = harklight_revision {
                params.push(string_field("harklightRevision", value));
            }
            if let Some(value) = harklight_answered_at {
                params.push(string_field("harklightAnsweredAt", value));
            }
            Ok(request(identity, "operator-rule", vec![], params))
        }
        Command::OperatorWithdraw {
            identity,
            request_id,
            reason,
        } => Ok(request(
            identity,
            "operator-withdraw",
            vec![],
            vec![
                string_field("request", request_id),
                string_field("reason", reason),
            ],
        )),
        Command::DecisionRequestsCatchup {
            identity,
            limit,
            cursor,
        } => {
            let mut params = Vec::new();
            if let Some(limit) = limit {
                params.push(format!("\"limit\":{limit}"));
            }
            if let Some(cursor) = cursor {
                params.push(format!("\"cursor\":{cursor}"));
            }
            Ok(request(
                identity,
                "decision-requests-catchup",
                vec![],
                params,
            ))
        }
        Command::DecisionRequests { identity, status } => {
            let mut params = Vec::new();
            if let Some(value) = status {
                params.push(string_field("status", value));
            }
            Ok(request(identity, "decision-requests", vec![], params))
        }
        Command::HarklightBriefingsCatchup {
            identity,
            limit,
            rule,
        } => {
            let mut params = Vec::new();
            if let Some(value) = limit {
                params.push(format!("\"limit\":{value}"));
            }
            if let Some(name) = rule {
                params.push(string_field("rule", name));
            }
            Ok(request(
                identity,
                "harklight-briefings-catchup",
                vec![],
                params,
            ))
        }
        Command::DecisionRequest {
            identity,
            request_id,
        } => Ok(request(
            identity,
            "decision-request",
            vec![],
            vec![string_field("request", request_id)],
        )),
        Command::AssignmentStopTurn {
            identity,
            assignment_id,
            reason,
        } => Ok(request(
            identity,
            "cancel",
            vec![],
            vec![
                string_field("assignmentId", assignment_id),
                string_field("reason", reason),
            ],
        )),
        Command::CancelTurn {
            identity,
            session_key,
        } => Ok(request(
            identity,
            "cancel",
            vec![string_field("sessionKey", session_key)],
            vec![],
        )),
        Command::RevokeAssignment {
            identity,
            assignment_id,
            reason,
        } => Ok(request(
            identity,
            "revoke-assignment",
            vec![],
            vec![
                string_field("assignmentId", assignment_id),
                string_field("reason", reason),
            ],
        )),
        Command::AssignmentOpenerAccept {
            identity,
            assignment_id,
            to_session_key,
        } => {
            let mut params = vec![string_field("assignmentId", assignment_id)];
            if let Some(to_session_key) = to_session_key {
                params.push(string_field("toSessionKey", to_session_key));
            }
            Ok(request(
                identity,
                "assignment-opener-accept",
                vec![],
                params,
            ))
        }
        Command::ReopenAssignment {
            identity,
            assignment_id,
            reason,
        } => Ok(request(
            identity,
            "reopen-assignment",
            vec![],
            vec![
                string_field("assignmentId", assignment_id),
                string_field("reason", reason),
            ],
        )),
        Command::RepairAssignment {
            identity,
            assignment_id,
            action,
            model,
            effort,
            context,
            outcome,
            turn_seq,
            idempotency_key,
        } => {
            let mut params = vec![
                string_field("assignmentId", assignment_id),
                string_field("action", action),
                string_field("idempotencyKey", idempotency_key),
            ];
            for (name, value) in [
                ("model", model),
                ("effort", effort),
                ("context", context),
                ("outcome", outcome),
            ] {
                if let Some(value) = value {
                    params.push(string_field(name, value));
                }
            }
            if let Some(value) = turn_seq {
                params.push(format!("\"turnSeq\":{value}"));
            }
            Ok(request(identity, "repair-assignment", vec![], params))
        }
        Command::AssignmentCommitRefCorrect {
            identity,
            assignment_id,
            commit_refs,
            reason,
            evidence_artifact_id,
            idempotency_key,
        } => Ok(request(
            identity,
            "assignment-commitref-correct",
            vec![],
            vec![
                string_field("assignmentId", assignment_id),
                format!(
                    "\"commitRefs\":{}",
                    serde_json::to_string(commit_refs).expect("commit refs are JSON serializable")
                ),
                string_field("reason", reason),
                string_field("evidenceArtifactId", evidence_artifact_id),
                string_field("idempotencyKey", idempotency_key),
            ],
        )),
        Command::WorkItemCreate {
            identity,
            owner_user_id,
            mementos,
            title,
            spec_ref_name,
            spec_ref_sha256,
            priority,
            idempotency_key,
        } => {
            let mut params = vec![string_field("title", title)];
            if let Some(owner) = owner_user_id {
                params.push(string_field("ownerUserId", owner));
            }
            if let Some(value) = spec_ref_name {
                params.push(string_field("specRefName", value));
            }
            if let Some(value) = spec_ref_sha256 {
                params.push(string_field("specRefSha256", value));
            }
            if let Some(value) = priority {
                params.push(format!("\"priority\":{value}"));
            }
            if let Some(value) = idempotency_key {
                params.push(string_field("idempotencyKey", value));
            }
            append_mementos(&mut params, mementos);
            Ok(request(identity, "work-item-create", vec![], params))
        }
        Command::WorkItemHandoff {
            identity,
            owner_user_id,
            work_item_id,
            title,
            delivery_owner,
            assignment_id,
            brief,
        } => {
            let mut params = Vec::new();
            if let Some(owner) = owner_user_id {
                params.push(string_field("ownerUserId", owner));
            }
            if let Some(value) = work_item_id {
                params.push(string_field("workItemId", value));
            }
            if let Some(value) = title {
                params.push(string_field("title", value));
            }
            params.push(string_field("deliveryOwnerSessionKey", delivery_owner));
            if let Some(value) = assignment_id {
                params.push(string_field("assignmentId", value));
            }
            params.push(string_field("brief", brief));
            Ok(request(identity, "work-item-handoff", vec![], params))
        }
        Command::WorkItemUpdate {
            identity,
            work_item_id,
            title,
            spec_ref_name,
            spec_ref_sha256,
            clear_spec_ref,
            delivery_owner,
            clear_delivery_owner,
            priority,
            body,
            clear_body,
        } => {
            let mut params = vec![string_field("workItemId", work_item_id)];
            if let Some(value) = body {
                params.push(string_field("body", value));
            }
            if *clear_body {
                params.push("\"body\":null".to_owned());
            }
            if let Some(value) = title {
                params.push(string_field("title", value));
            }
            if *clear_spec_ref {
                params.push("\"specRefName\":null".to_owned());
                params.push("\"specRefSha256\":null".to_owned());
            } else {
                if let Some(value) = spec_ref_name {
                    params.push(string_field("specRefName", value));
                }
                if let Some(value) = spec_ref_sha256 {
                    params.push(string_field("specRefSha256", value));
                }
            }
            if let Some(value) = delivery_owner {
                params.push(string_field("deliveryOwnerSessionKey", value));
            }
            if *clear_delivery_owner {
                params.push("\"deliveryOwnerSessionKey\":null".to_owned());
            }
            if let Some(value) = priority {
                params.push(format!("\"priority\":{value}"));
            }
            Ok(request(identity, "work-item-update", vec![], params))
        }
        Command::WorkItemWait {
            identity,
            work_item_id,
            assignment,
            decision,
            condition_kind,
            condition_scope,
            after_ms,
            wait_reason,
        } => {
            let mut params = vec![
                string_field("workItemId", work_item_id),
                string_field("waitReason", wait_reason),
            ];
            if let Some(value) = after_ms {
                params.push(format!("\"afterMs\":{value}"));
            }
            for (key, value) in [
                ("assignmentId", assignment),
                ("decisionRequestId", decision),
                ("conditionKind", condition_kind),
                ("conditionScope", condition_scope),
            ] {
                if let Some(value) = value {
                    params.push(string_field(key, value));
                }
            }
            Ok(request(identity, "work-item-wait", vec![], params))
        }
        Command::WorkItemWaitWithdraw {
            identity,
            work_item_id,
        } => Ok(request(
            identity,
            "work-item-wait-withdraw",
            vec![],
            vec![string_field("workItemId", work_item_id)],
        )),
        Command::WorkItemGet {
            identity,
            work_item_id,
        } => Ok(request(
            identity,
            "work-item-get",
            vec![],
            vec![string_field("workItemId", work_item_id)],
        )),
        Command::WorkItemTrace {
            identity,
            work_item_id,
        } => Ok(request(
            identity,
            "work-item-trace",
            vec![],
            vec![string_field("workItemId", work_item_id)],
        )),
        Command::Attend { identity, high } => {
            // The tier only; the turn is the caller's running turn, which the
            // substrate derives — the CLI never names a turn.
            let params = if *high {
                vec!["\"high\":true".to_owned()]
            } else {
                vec![]
            };
            Ok(request(identity, "attend", vec![], params))
        }
        Command::Breathing {
            identity,
            target_kind,
            target_id,
        } => Ok(request(
            identity,
            "breathing",
            vec![],
            vec![
                string_field("targetKind", target_kind),
                string_field("targetId", target_id),
            ],
        )),
        Command::Transcript {
            roles,
            no_notices,
            since,
            text: _,
            identity,
            session,
            name,
            before,
            after,
            limit,
        } => {
            // The retrieval key travels as an ordinary body PARAM, never as a
            // top-level typed target: transcript is declared non-target at the
            // router, which refuses any top-level targeting field.
            let mut params = Vec::new();
            if let Some(session) = session {
                params.push(string_field("sessionKey", session));
            }
            if let Some(name) = name {
                params.push(string_field("name", name));
            }
            if let Some(before) = before {
                params.push(string_field("before", before));
            }
            if let Some(after) = after {
                params.push(string_field("after", after));
            }
            if let Some(limit) = limit {
                params.push(format!("\"limit\":{limit}"));
            }
            if !roles.is_empty() {
                params.push(format!(
                    "\"roles\":{}",
                    serde_json::to_string(roles).unwrap()
                ));
            }
            if *no_notices {
                params.push("\"noNotices\":true".to_owned());
            }
            if let Some(since) = since {
                params.push(string_field("since", since));
            }
            Ok(request(identity, "transcript", vec![], params))
        }
        Command::Toplines {
            identity,
            filters,
            tree,
        } => {
            let mut params = filter_params(filters);
            if *tree {
                params.push("\"tree\":true".to_owned());
            }
            Ok(request(identity, "execution-map", vec![], params))
        }
        // Every selector travels as an ordinary body PARAM: both verbs are declared
        // non-target at the router, and --session is a COHORT FILTER over creator
        // identity, not a target to resolve.
        //
        // The two arms are separate because assignment selection has NO filters to
        // send — `filter_params` is unreachable from it, so nothing can leak a
        // filter the reader would then ignore.
        Command::Topline {
            identity,
            selection:
                ToplineSelection::Under {
                    work_item_id,
                    filters,
                },
        } => {
            let mut params = filter_params(filters);
            params.push(string_field("under", work_item_id));
            Ok(request(identity, "execution-map-select", vec![], params))
        }
        Command::Topline {
            identity,
            selection: ToplineSelection::Assignments(ids),
        } => {
            let list = ids
                .iter()
                .map(|id| serde_json::Value::String(id.clone()))
                .collect::<Vec<_>>();

            Ok(request(
                identity,
                "execution-map-select",
                vec![],
                vec![format!(
                    "\"assignments\":{}",
                    serde_json::Value::Array(list)
                )],
            ))
        }
        Command::ToplineMutation {
            identity,
            verb,
            params,
        } => Ok(request(
            identity,
            verb,
            vec![],
            params
                .iter()
                .map(|(name, value)| string_field(name, value))
                .collect(),
        )),
        Command::DurableToplines { identity, state } => {
            let params = state
                .as_ref()
                .map(|value| vec![string_field("state", value)])
                .unwrap_or_default();
            Ok(request(identity, "toplines", vec![], params))
        }
        Command::DurableTopline {
            identity,
            topline_id,
            history,
        } => {
            let mut params = vec![string_field("toplineId", topline_id)];
            if *history {
                params.push("\"history\":true".to_owned());
            }
            Ok(request(identity, "topline", vec![], params))
        }
        Command::WorkItemIcebox {
            identity,
            work_item_id,
            reason,
        } => Ok(request(
            identity,
            "work-item-icebox",
            vec![],
            vec![
                string_field("workItemId", work_item_id),
                string_field("reason", reason),
            ],
        )),
        Command::WorkItemReopen {
            identity,
            work_item_id,
        } => Ok(request(
            identity,
            "work-item-reopen",
            vec![],
            vec![string_field("workItemId", work_item_id)],
        )),
        Command::WorkItemClose {
            identity,
            work_item_id,
            reason,
        } => {
            let mut params = vec![string_field("workItemId", work_item_id)];
            if let Some(value) = reason {
                params.push(string_field("reason", value));
            }
            Ok(request(identity, "work-item-close", vec![], params))
        }
        Command::WorkItemFail {
            identity,
            work_item_id,
            reason,
        } => {
            let mut params = vec![string_field("workItemId", work_item_id)];
            if let Some(value) = reason {
                params.push(string_field("reason", value));
            }
            Ok(request(identity, "work-item-fail", vec![], params))
        }
        Command::Attest {
            identity,
            mementos,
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
        } => {
            let mut params = vec![
                string_field("assignmentId", assignment_id),
                string_field("kind", kind),
            ];
            if let Some(value) = note {
                params.push(string_field("note", value));
            }
            if let Some(value) = verdict {
                params.push(string_field("verdictKind", value));
            }
            if let Some(value) = commit_refs {
                params.push(format!(
                    "\"commitRefs\":{}",
                    serde_json::to_string(value).expect("commit refs are JSON serializable")
                ));
            }
            if let Some(value) = artifact_id {
                params.push(string_field("artifactId", value));
            }
            if let Some(value) = content_sha256 {
                params.push(string_field("contentSha256", value));
            }
            append_mementos(&mut params, mementos);
            if let Some(value) = wait_id {
                params.push(string_field("waitId", value));
            }
            if let Some(value) = release_fact_kind {
                params.push(string_field("releaseFactKind", value));
            }
            if let Some(value) = release_fact_scope {
                params.push(string_field("releaseFactScope", value));
            }
            if let Some(value) = release_fact_principal_ref {
                params.push(string_field("releaseFactPrincipalRef", value));
            }
            Ok(request(identity, "attest", vec![], params))
        }
        Command::MementoSet {
            identity,
            record,
            name,
            values,
            clear,
        } => {
            let mut params = vec![string_field("record", record), string_field("name", name)];
            if *clear {
                params.push("\"clear\":true".to_owned());
            } else {
                params.push(format!(
                    "\"values\":{}",
                    serde_json::to_string(values).expect("strings are JSON serializable")
                ));
            }
            Ok(request(identity, "memento-set", vec![], params))
        }
        Command::Mementos {
            identity,
            record,
            history,
            name,
            limit,
            cursor,
        } => {
            let mut params = vec![string_field("record", record)];
            if *history {
                params.push("\"history\":true".to_owned());
            }
            if let Some(value) = name {
                params.push(string_field("name", value));
            }
            if let Some(value) = limit {
                params.push(format!("\"limit\":{value}"));
            }
            if let Some(value) = cursor {
                params.push(string_field("cursor", value));
            }
            Ok(request(identity, "mementos", vec![], params))
        }
        Command::Attests {
            identity,
            assignment_id,
        } => Ok(request(
            identity,
            "attests",
            vec![],
            vec![string_field("assignmentId", assignment_id)],
        )),
        Command::CheckAttest {
            identity,
            attest_id,
        } => Ok(request(
            identity,
            "check-attest",
            vec![],
            vec![string_field("attestId", attest_id)],
        )),
        Command::AssignmentGet {
            identity,
            assignment_id,
            fact_id,
        } => {
            let mut params = vec![string_field("assignmentId", assignment_id)];
            if let Some(fact_id) = fact_id {
                params.push(format!("\"factId\":{fact_id}"));
            }
            Ok(request(identity, "assignment-get", vec![], params))
        }
        Command::Assignments {
            identity,
            target,
            state,
        } => {
            let fields = target
                .as_ref()
                .map(|target| match target {
                    Target::Session(value) => string_field("sessionKey", value),
                    Target::Role(value) => string_field("role", value),
                    Target::User(_) => unreachable!("assignments has no user target"),
                })
                .into_iter()
                .collect();
            let params = state
                .as_ref()
                .map(|value| vec![string_field("state", value)])
                .unwrap_or_default();
            Ok(request(identity, "assignments", fields, params))
        }
        Command::CancelWake { identity, wake_id } => Ok(request(
            identity,
            "wake",
            vec![],
            vec![string_field("cancelWakeId", wake_id)],
        )),
        Command::ResumeClaim {
            identity,
            session_key,
            turn_seq,
        } => Ok(request(
            identity,
            "resume-claim",
            vec![],
            vec![
                string_field("sessionKey", session_key),
                format!("\"turnSeq\":{turn_seq}"),
            ],
        )),
        Command::SettleTurn {
            identity,
            session_key,
            turn_seq,
            outcome,
            reason,
            idempotency_key,
        } => Ok(request(
            identity,
            "settle-turn",
            vec![],
            vec![
                string_field("sessionKey", session_key),
                format!("\"turnSeq\":{turn_seq}"),
                string_field("outcome", outcome),
                string_field("reason", reason),
                string_field("idempotencyKey", idempotency_key),
            ],
        )),
        Command::IdentityEdit {
            identity,
            idempotency_key,
            archetype,
            manifest,
            skill,
            remove,
            content,
        } => {
            let mut params = vec![
                string_field("idempotencyKey", idempotency_key),
                string_field("archetype", archetype),
                format!("\"manifest\":{manifest}"),
                format!("\"remove\":{remove}"),
            ];
            if let Some(value) = skill {
                params.push(string_field("skill", value));
            }
            if let Some(value) = content {
                params.push(string_field("content", value));
            }
            Ok(request(identity, "identity-edit", vec![], params))
        }
        Command::SubtreeGuidanceSet {
            identity,
            name,
            archetypes,
            text,
        } => {
            let mut params = vec![string_field("name", name), string_field("text", text)];
            if let Some(value) = archetypes {
                params.push(format!(
                    "\"archetypes\":{}",
                    serde_json::to_string(value).expect("strings are JSON serializable")
                ));
            }
            Ok(request(identity, "subtree-guidance-set", vec![], params))
        }
        Command::SubtreeGuidanceWithdraw { identity, name } => Ok(request(
            identity,
            "subtree-guidance-withdraw",
            vec![],
            vec![string_field("name", name)],
        )),
        Command::SubtreeGuidanceShow {
            identity,
            session_key,
        } => Ok(request(
            identity,
            "subtree-guidance-show",
            vec![],
            session_key
                .as_ref()
                .map(|value| vec![string_field("sessionKey", value)])
                .unwrap_or_default(),
        )),
        Command::IdentityStatus {
            identity,
            archetype,
        } => Ok(request(
            identity,
            "identity-status",
            vec![],
            archetype
                .as_ref()
                .map(|value| vec![string_field("archetype", value)])
                .unwrap_or_default(),
        )),
        Command::IdentityRelearn {
            identity,
            idempotency_key,
            action,
        } => Ok(request(
            identity,
            "identity-relearn",
            vec![],
            std::iter::once(string_field("idempotencyKey", idempotency_key))
                .chain(action.as_ref().map(|value| string_field("action", value)))
                .collect(),
        )),
        Command::IdentityRepoint {
            identity,
            session_key,
            archetype,
        } => Ok(request(
            identity,
            "identity-repoint",
            vec![string_field("sessionKey", session_key)],
            vec![string_field("archetype", archetype)],
        )),
        Command::Learn {
            identity,
            idempotency_key,
            name,
        } => Ok(request(
            identity,
            "learn",
            vec![],
            vec![
                string_field("idempotencyKey", idempotency_key),
                string_field("name", name),
            ],
        )),
        Command::Unlearn {
            identity,
            idempotency_key,
            name,
        } => Ok(request(
            identity,
            "unlearn",
            vec![],
            vec![
                string_field("idempotencyKey", idempotency_key),
                string_field("name", name),
            ],
        )),
        Command::KungfuList { identity } => Ok(request(identity, "kungfu-list", vec![], vec![])),
        Command::KungfuSetup { identity, name } => Ok(request(
            identity,
            "kungfu-setup",
            vec![],
            vec![string_field("name", name)],
        )),
        Command::SentinelEnable { identity, name } => Ok(request(
            identity,
            "sentinel-enable",
            vec![],
            vec![string_field("name", name)],
        )),
        Command::SentinelDisable { identity, name } => Ok(request(
            identity,
            "sentinel-disable",
            vec![],
            vec![string_field("name", name)],
        )),
        Command::SentinelList { identity } => {
            Ok(request(identity, "sentinel-list", vec![], vec![]))
        }
        Command::SentinelEvents { identity } => {
            Ok(request(identity, "sentinel-events", vec![], vec![]))
        }
        Command::SentinelPost {
            identity,
            event,
            key,
            details,
        } => Ok(request(
            identity,
            "sentinel-post",
            vec![],
            vec![
                string_field("event", event),
                string_field("key", key),
                string_list_field("detail", details),
            ],
        )),
        Command::SentinelDemand { identity, prefixes } => Ok(request(
            identity,
            "sentinel-demand",
            vec![],
            vec![string_list_field("kindPrefixes", prefixes)],
        )),
        Command::SentinelSubscribe {
            identity,
            event,
            where_values,
            mode,
            fallback_ms,
        } => {
            let mut params = vec![
                string_field("event", event),
                string_list_field("where", where_values),
                string_field("mode", mode),
            ];
            if let Some(ms) = fallback_ms {
                params.push(format!("\"fallbackMs\":{ms}"));
            }
            Ok(request(identity, "sentinel-subscribe", vec![], params))
        }
        Command::SentinelSubscriptions { identity } => {
            Ok(request(identity, "sentinel-subscriptions", vec![], vec![]))
        }
        Command::SentinelUnsubscribe {
            identity,
            subscription_id,
        } => Ok(request(
            identity,
            "sentinel-unsubscribe",
            vec![],
            vec![string_field("subscriptionId", subscription_id)],
        )),
        Command::SentinelEnvSet {
            identity,
            host,
            sentinel,
            name,
            value,
        } => {
            let mut params = vec![
                string_field("sentinel", sentinel),
                string_field("name", name),
                string_field("value", value),
            ];
            if let Some(value) = host {
                params.push(string_field("host", value));
            }
            Ok(request(identity, "host-env-set", vec![], params))
        }
        Command::SentinelEnvList {
            identity,
            host,
            sentinel,
        } => {
            let mut params = vec![string_field("sentinel", sentinel)];
            if let Some(value) = host {
                params.push(string_field("host", value));
            }
            Ok(request(identity, "host-env-list", vec![], params))
        }
        Command::SentinelEnvUnset {
            identity,
            host,
            sentinel,
            name,
        } => {
            let mut params = vec![
                string_field("sentinel", sentinel),
                string_field("name", name),
            ];
            if let Some(value) = host {
                params.push(string_field("host", value));
            }
            Ok(request(identity, "host-env-unset", vec![], params))
        }
        Command::IdentityApply {
            identity,
            session_key,
            all,
        } => {
            let mut params = vec![format!("\"all\":{all}")];
            if let Some(value) = session_key {
                params.push(string_field("sessionKey", value));
            }
            Ok(request(identity, "identity-apply", vec![], params))
        }
        Command::Onboard {
            identity,
            provider,
            owner_user_id,
            account,
            label,
            ..
        } => {
            let mut params = vec![string_field("provider", provider)];
            if let Some(owner) = owner_user_id {
                params.push(string_field("ownerUserId", owner));
            }
            if let Some(account) = account {
                params.push(string_field("account", account));
            }
            if let Some(label) = label {
                params.push(string_field("label", label));
            }
            Ok(request(identity, "onboard", vec![], params))
        }
        Command::AddUser {
            identity,
            user_id,
            admin,
        } => Ok(request(
            identity,
            "add-user",
            vec![],
            vec![
                string_field("userId", user_id),
                format!("\"isAdmin\":{admin}"),
            ],
        )),
        Command::ConfigGet {
            identity,
            setting,
            harness,
        } => {
            let mut params = vec![
                string_field("action", "get"),
                string_field("setting", setting),
            ];
            if let Some(harness) = harness {
                params.push(string_field("harness", harness));
            }
            Ok(request(identity, "config", vec![], params))
        }
        Command::ConfigSet {
            identity,
            setting,
            value,
            harness,
        } => {
            let encoded_value = if matches!(
                setting.as_str(),
                "default-priority" | "holder-prod-hourly-cap" | "holder-prod-quiet-minutes"
            ) {
                format!("\"value\":{value}")
            } else {
                string_field("value", value)
            };
            let mut params = vec![
                string_field("action", "set"),
                string_field("setting", setting),
                encoded_value,
            ];
            if let Some(harness) = harness {
                params.push(string_field("harness", harness));
            }
            Ok(request(identity, "config", vec![], params))
        }
        Command::HolderProdReport {
            identity,
            since,
            until,
        } => {
            let mut params = Vec::new();
            if let Some(since) = since {
                params.push(format!(r#""since":{since}"#));
            }
            if let Some(until) = until {
                params.push(format!(r#""until":{until}"#));
            }
            Ok(request(identity, "holder-prod-report", vec![], params))
        }
        Command::HostEnvSet {
            identity,
            host,
            harness,
            name,
            value,
        } => Ok(request(
            identity,
            "host-env-set",
            vec![],
            vec![
                string_field("host", host),
                string_field("harness", harness),
                string_field("name", name),
                string_field("value", value),
            ],
        )),
        Command::HostEnvList {
            identity,
            host,
            harness,
        } => {
            let mut params = Vec::new();
            if let Some(value) = host {
                params.push(string_field("host", value));
            }
            if let Some(value) = harness {
                params.push(string_field("harness", value));
            }
            Ok(request(identity, "host-env-list", vec![], params))
        }
        Command::HostEnvUnset {
            identity,
            host,
            harness,
            name,
        } => Ok(request(
            identity,
            "host-env-unset",
            vec![],
            vec![
                string_field("host", host),
                string_field("harness", harness),
                string_field("name", name),
            ],
        )),
        Command::HostToolchainSet {
            identity,
            host,
            dirs,
        } => Ok(request(
            identity,
            "host-toolchain-set",
            vec![],
            vec![
                string_field("host", host),
                format!(
                    "\"dirs\":{}",
                    serde_json::to_string(dirs).expect("toolchain directories serialize")
                ),
            ],
        )),
        Command::HarnessProcessSettle {
            identity,
            launch_id,
            adapter_key,
        } => Ok(request(
            identity,
            "harness-process-settle",
            vec![],
            vec![
                string_field("launchId", launch_id),
                string_field("adapterKey", adapter_key),
            ],
        )),
        Command::HarnessProcesses { identity } => {
            Ok(request(identity, "harness-processes", vec![], vec![]))
        }
    }
}

pub fn build_onboard_phase_request(
    identity: &Identity,
    provider: &str,
    phase: &str,
    kind: &str,
    machine: Option<&str>,
    lease_id: Option<&str>,
    reason: Option<&str>,
    source: Option<&str>,
) -> RequestSpec {
    // `kind` rides on EVERY phase, not just finish, so the conversation is
    // self-describing in a gateway log. Only finish acts on it.
    let mut params = vec![
        string_field("provider", provider),
        string_field("phase", phase),
        string_field("kind", kind),
    ];
    if let Some(machine) = machine {
        params.push(string_field("machine", machine));
    }
    if let Some(lease_id) = lease_id {
        params.push(string_field("leaseId", lease_id));
    }
    if let Some(reason) = reason {
        params.push(string_field("reason", reason));
    }
    if let Some(source) = source {
        params.push(string_field("source", source));
    }
    request(identity, "onboard", vec![], params)
        .with_attempt_context(Some(CommandContext::onboard()))
}

/// Build a `wake --user <owner>` request carrying the onboarding sign-in prompt, so the
/// operator who cannot see the ceremony's terminal still receives the URL+code. The wake
/// row IS the durable record of the delivery -- it persists in the substrate
/// with the code text, the target, and timestamps.
///
/// `userId` is a target field and `prompt` a param, exactly as `Command::Wake` builds them.
pub fn build_operator_wake_request(
    identity: &Identity,
    owner_user_id: &str,
    prompt: &str,
) -> RequestSpec {
    request(
        identity,
        "wake",
        vec![string_field("userId", owner_user_id)],
        vec![string_field("prompt", prompt)],
    )
    .with_attempt_context(Some(CommandContext::onboard()))
}

pub fn build_register_host_request(
    identity: &Identity,
    name: &str,
    ssh: &str,
    base_dir: &str,
    cli_bin: &str,
    adapter_bin_dir: &str,
) -> RequestSpec {
    request(
        identity,
        "register-host",
        vec![],
        vec![
            string_field("name", name),
            string_field("ssh", ssh),
            string_field("baseDir", base_dir),
            string_field("cliBin", cli_bin),
            string_field("adapterBinDir", adapter_bin_dir),
        ],
    )
    .with_attempt_context(Some(CommandContext::assimilate_registration()))
}

pub fn build_update_clients_request(identity: &Identity) -> RequestSpec {
    request(identity, "update-clients", vec![], vec![])
        .with_attempt_context(Some(CommandContext::update_clients()))
}

pub fn discover() -> Result<Endpoint, String> {
    #[allow(deprecated)]
    let home = std::env::home_dir().unwrap_or_default();
    let cwd = std::env::current_dir().map_err(|error| error.to_string())?;
    discover_with(env_setting, &cwd, &home)
}

/// An unset setting is quiet. A set but non-Unicode one is ignored as before,
/// with a warning naming the variable (never its value).
pub(crate) fn env_setting(name: &str) -> Option<String> {
    match std::env::var(name) {
        Ok(value) => Some(value),
        Err(std::env::VarError::NotPresent) => None,
        Err(std::env::VarError::NotUnicode(_)) => {
            eprintln!("tightbeam: {name} is not valid Unicode; ignoring it");
            None
        }
    }
}

pub fn discover_from(base_dir: &Path) -> Result<Endpoint, String> {
    endpoint_from_gateway_file(&base_dir.join("gateway.json"))
}

// One resolver, shared with the gateway. This read TIGHTBEAM_HOME alone, so with
// TIGHTBEAM_BASE_DIR set -- the variable the README documents and both service
// units set -- discovery looked for gateway.json in a DIFFERENT org than the one
// the service booted, and found whatever happened to be at the default path.
fn gateway_config_path<F>(get_env: &F, home_dir: &Path) -> PathBuf
where
    F: Fn(&str) -> Option<String>,
{
    crate::base_dir::resolve_with(get_env, home_dir).join("gateway.json")
}

fn discover_with<F>(get_env: F, cwd: &Path, home_dir: &Path) -> Result<Endpoint, String>
where
    F: Fn(&str) -> Option<String>,
{
    if let Some(endpoint) = explicit_endpoint_with(&get_env)? {
        return Ok(endpoint);
    }

    let session_root = get_env("TIGHTBEAM_SESSION_DISCOVERY_ROOT").map(PathBuf::from);
    if let Some(endpoint) = discover_session_with_root(cwd, session_root.as_deref())? {
        return Ok(endpoint);
    }

    let path = gateway_config_path(&get_env, home_dir);
    endpoint_from_gateway_file(&path)
}

fn explicit_endpoint_with<F>(get_env: F) -> Result<Option<Endpoint>, String>
where
    F: Fn(&str) -> Option<String>,
{
    let url = get_env("TIGHTBEAM_URL").filter(|value| !value.is_empty());
    let token = get_env("TIGHTBEAM_TOKEN").filter(|value| !value.is_empty());
    match (url, token) {
        (Some(base), Some(token)) => Ok(Some(Endpoint {
            base,
            token,
            origin: Origin::Named,
        })),
        (None, None) => Ok(None),
        _ => Err(
            "explicit gateway settings require both TIGHTBEAM_URL and TIGHTBEAM_TOKEN".to_owned(),
        ),
    }
}

fn discover_session_from(cwd: &Path) -> Result<Option<Endpoint>, String> {
    let root = std::env::var_os("TIGHTBEAM_SESSION_DISCOVERY_ROOT").map(PathBuf::from);
    discover_session_with_root(cwd, root.as_deref())
}

fn discover_session_with_root(cwd: &Path, root: Option<&Path>) -> Result<Option<Endpoint>, String> {
    for directory in cwd.ancestors() {
        // A test run may live under a real session. Never search outside its root,
        // including when a child changes cwd to a temporary directory elsewhere.
        if root.is_some_and(|root| !directory.starts_with(root)) {
            break;
        }
        let path = directory.join(".tightbeam-session");
        if !path.exists() {
            continue;
        }

        let encoded = fs::read_to_string(&path)
            .map_err(|error| format!("malformed session file '{}': {error}", path.display()))?;
        let config: Value = serde_json::from_str(&encoded)
            .map_err(|error| format!("malformed session file '{}': {error}", path.display()))?;
        let base = config
            .get("url")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("malformed session file '{}': missing url", path.display()))?;
        let token = config
            .get("token")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("malformed session file '{}': missing token", path.display()))?;
        return Ok(Some(Endpoint {
            // A satellite's session file carries the gateway's ADVERTISED (websocket)
            // url; this base roots an HTTP `/agent/dispatch`. Same normalization the
            // gateway.json reader applies (815d27e) -- the two readers of one url must
            // agree, and this one was missed.
            base: http_scheme(base),
            token: token.to_owned(),
            origin: Origin::Session(path),
        }));
    }

    Ok(None)
}

/// The advertised url names the WEBSOCKET wire; this base roots an HTTP path.
///
/// A gateway writes what it advertises to clients (`ws://host:port`), which is the
/// right answer for the wire and the wrong scheme for `/agent/dispatch` -- the http
/// client refuses it outright rather than treating it as http. Same host, same port,
/// same server; only the scheme differs, so the scheme is all this changes.
fn http_scheme(url: &str) -> String {
    match url.split_once("://") {
        Some(("ws", rest)) => format!("http://{rest}"),
        Some(("wss", rest)) => format!("https://{rest}"),
        _ => url.to_owned(),
    }
}

fn endpoint_from_gateway_file(path: &Path) -> Result<Endpoint, String> {
    let encoded = fs::read_to_string(path).map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            format!(
                "ENOENT: no such file or directory, open '{}'",
                path.display()
            )
        } else {
            error.to_string()
        }
    })?;
    let config: Value = serde_json::from_str(&encoded).map_err(|error| error.to_string())?;
    let token = config
        .get("cliToken")
        .and_then(Value::as_str)
        .unwrap_or("undefined")
        .to_owned();
    // A SATELLITE's file names the gateway's advertised url, because the gateway
    // is somewhere else; the gateway host's own file carries a port, and 127.0.0.1
    // is correct there and nowhere else. The gateway writes both (Placement) and
    // only ever writes one of the two shapes per machine.
    let base = match config.get("url").and_then(Value::as_str) {
        Some(url) if !url.is_empty() => http_scheme(url),
        _ => {
            let port = config
                .get("port")
                .map(Value::to_string)
                .unwrap_or_else(|| "undefined".to_owned());
            format!("http://127.0.0.1:{port}")
        }
    };
    Ok(Endpoint {
        base,
        token,
        origin: Origin::Provisioned,
    })
}

/// What a machine's provisioned `gateway.json` says about the MACHINE ITSELF.
///
/// Deliberately separate from `Endpoint`, which answers a different question: where to
/// send a request. An operator ceremony acts on the machine it is running on, and on a
/// satellite the two answers differ -- the endpoint points at the gateway, while the
/// ceremony must name the satellite.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Provisioned {
    /// A satellite's file. It names the gateway's advertised url, and carries this
    /// host's REGISTERED name unless an older gateway wrote it (`Placement.write_endpoint`
    /// has included `machine` since 4dd0d39; a gateway restart rewrites every host's).
    Satellite { machine: Option<String> },
    /// The gateway host's own file: a port, and no machine. The gateway defaults an
    /// unnamed onboarding machine to its own hostname, which is correct exactly here.
    GatewayHost,
    /// No provisioned file, so this machine cannot say what it is registered as.
    Absent,
}

/// Read the provisioning of the machine this process is running on.
pub fn provisioned() -> Provisioned {
    provisioned_in(&crate::base_dir::resolve())
}

fn provisioned_in(base_dir: &Path) -> Provisioned {
    let Ok(encoded) = fs::read_to_string(base_dir.join("gateway.json")) else {
        return Provisioned::Absent;
    };
    let Ok(config) = serde_json::from_str::<Value>(&encoded) else {
        return Provisioned::Absent;
    };
    let text = |key: &str| {
        config
            .get(key)
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .map(str::to_owned)
    };
    // The url/port split is the same one `endpoint_from_gateway_file` reads, and for the
    // same reason: only a satellite's file names a url.
    match text("url") {
        Some(_) => Provisioned::Satellite {
            machine: text("machine"),
        },
        None => Provisioned::GatewayHost,
    }
}

pub fn send(request: &RequestSpec) -> Result<Option<Value>, String> {
    let endpoint = discover()?;
    send_to(&endpoint, request)
}

pub(crate) enum SessionSendError {
    Transport(String),
    Response { code: String, message: String },
}

/// Send an ordinary wake while preserving the distinction between a transport
/// failure (the gateway may have committed it) and a decoded gateway refusal.
pub(crate) fn send_to_for_session(
    endpoint: &Endpoint,
    request: &RequestSpec,
) -> Result<Option<Value>, SessionSendError> {
    let call = gateway_request(
        "POST",
        endpoint,
        request.path,
        Some(Duration::from_secs(15)),
    )
    .set("content-type", "application/json")
    .send_string(&request.body_json);

    let (status, response) = match call {
        Ok(response) => (response.status(), response),
        Err(ureq::Error::Status(status, response)) => (status, response),
        Err(ureq::Error::Transport(error)) => {
            return Err(SessionSendError::Transport(error.to_string()));
        }
    };
    let encoded = response
        .into_string()
        .map_err(|error| SessionSendError::Transport(error.to_string()))?;
    parse_session_response(status, &encoded)
}

fn parse_session_response(status: u16, encoded: &str) -> Result<Option<Value>, SessionSendError> {
    let json: Value =
        serde_json::from_str(encoded).map_err(|error| SessionSendError::Response {
            code: "server_error".to_owned(),
            message: format!(
                "gateway returned an invalid response ({})",
                json_error_position(&error)
            ),
        })?;

    if !(200..300).contains(&status) {
        return Err(session_gateway_error(json.get("error").unwrap_or(&json)));
    }

    if let Some(error) = json.get("error").filter(|error| !error.is_null()) {
        return Err(session_gateway_error(error));
    }

    if let Some(pending) = json.get("decisionPending") {
        return Err(SessionSendError::Response {
            code: pending
                .get("code")
                .and_then(Value::as_str)
                .unwrap_or("decision_pending")
                .to_owned(),
            message: pending
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("this action needs an owner decision")
                .to_owned(),
        });
    }

    Ok(json.get("result").cloned())
}

/// The decoder class and position only; never the response bytes.
fn json_error_position(error: &serde_json::Error) -> String {
    format!(
        "{:?} at line {}, column {}",
        error.classify(),
        error.line(),
        error.column()
    )
}

fn session_gateway_error(error: &Value) -> SessionSendError {
    SessionSendError::Response {
        code: error
            .get("code")
            .and_then(Value::as_str)
            .unwrap_or("server_error")
            .to_owned(),
        message: error
            .get("message")
            .and_then(Value::as_str)
            .filter(|message| !message.is_empty())
            .unwrap_or("gateway refused the wake")
            .to_owned(),
    }
}

pub(crate) fn send_to(endpoint: &Endpoint, request: &RequestSpec) -> Result<Option<Value>, String> {
    send_to_with_deadline(endpoint, request, None)
}

pub(crate) fn send_to_with_deadline(
    endpoint: &Endpoint,
    request: &RequestSpec,
    deadline: Option<Instant>,
) -> Result<Option<Value>, String> {
    send_to_with_default_deadline(endpoint, request, deadline, Instant::now())
}

fn send_to_with_default_deadline(
    endpoint: &Endpoint,
    request: &RequestSpec,
    deadline: Option<Instant>,
    started: Instant,
) -> Result<Option<Value>, String> {
    if request.path == "/agent/session-diagnose" {
        let limit = (Instant::now() + Duration::from_secs(2))
            .min(deadline.unwrap_or_else(|| Instant::now() + Duration::from_secs(2)));
        let endpoint = endpoint.clone();
        let request = request.clone();
        return diagnostic_exchange(limit, move |remaining| {
            send_diagnostic_with_timeout(&endpoint, &request, Some(remaining))
        });
    }
    if let Some(deadline) = deadline {
        let endpoint = endpoint.clone();
        let request = request.clone();
        return crate::lease::until(deadline, move |remaining| {
            send_to_with_timeout(&endpoint, &request, Some(remaining))
        })
        .map_err(|()| ceremony_expired())?;
    }

    send_with_gateway_timeout(endpoint, request, started, DEFAULT_GATEWAY_TIMEOUT)
}

fn send_with_gateway_timeout(
    endpoint: &Endpoint,
    request: &RequestSpec,
    started: Instant,
    timeout: Duration,
) -> Result<Option<Value>, String> {
    let deadline = started + timeout;
    let endpoint = endpoint.clone();
    let worker_request = request.clone();
    let state = Arc::new(Mutex::new(DeadlineAttempt::default()));
    let worker_state = Arc::clone(&state);
    crate::lease::until(deadline, move |remaining| {
        send_to_with_attempt_state(
            &endpoint,
            &worker_request,
            GatewayBudget::Default(remaining),
            &worker_state,
        )
    })
    .map_err(|()| expire_gateway_attempt(request, timeout, &state))?
}

fn expire_gateway_attempt(
    request: &RequestSpec,
    timeout: Duration,
    state: &Mutex<DeadlineAttempt>,
) -> String {
    let mut state = state.lock().expect("gateway attempt lock");
    state.expired = true;
    if let Some(attempt) = state.attempt.take() {
        state.completed_failure = Some(attempt.fail_deadline(&receipt_base(request)));
    }
    let attempt = state.completed_failure.as_ref().map(|item| item.render());
    let message = format!("gateway request timed out after {} ms", timeout.as_millis());
    let mut fields = serde_json::Map::new();
    fields.insert(
        "error".to_owned(),
        serde_json::json!({"code": "request_timeout", "message": message}),
    );
    insert_attempt(&mut fields, attempt);
    if is_tune(request) {
        machine_line(flattened(fields))
    } else {
        two_readings(human_with_attempt(message, attempt), fields)
    }
}

#[derive(Default)]
struct DeadlineAttempt {
    attempt: Option<Arc<crate::attempt_diagnostic::observation::Attempt>>,
    completed_failure: Option<crate::attempt_diagnostic::observation::CompletedAttempt>,
    expired: bool,
}

fn receipt_base(request: &RequestSpec) -> PathBuf {
    request
        .receipt_base_override
        .clone()
        .unwrap_or_else(crate::base_dir::resolve)
}

// Bounds the caller's whole exchange, including synchronous DNS/proxy lookup.
// As in lease::until, an uninterruptible resolver can outlive the deadline in
// the detached thread until it returns or this CLI process exits. This request
// is read-only; a client timeout does not cancel server work or a pending tune.
fn diagnostic_exchange<F>(deadline: Instant, work: F) -> Result<Option<Value>, String>
where
    F: FnOnce(Duration) -> Result<Option<Value>, String> + Send + 'static,
{
    crate::lease::until(deadline, work)
        .map_err(|()| "diagnostic_transport_unavailable".to_owned())?
}

fn send_diagnostic_with_timeout(
    endpoint: &Endpoint,
    request: &RequestSpec,
    timeout: Option<Duration>,
) -> Result<Option<Value>, String> {
    let call = gateway_request("POST", endpoint, request.path, timeout)
        .set("Content-Type", "application/json")
        .send_string(&request.body_json);
    let (status, response) = match call {
        Ok(response) => (response.status(), response),
        Err(ureq::Error::Status(status, response)) => (status, response),
        Err(ureq::Error::Transport(error)) => {
            eprintln!(
                "tightbeam: diagnostic request transport failed ({:?})",
                error.kind()
            );
            return Err("diagnostic_transport_unavailable".to_owned());
        }
    };
    let mut encoded = String::new();
    response
        .into_reader()
        .take(4097)
        .read_to_string(&mut encoded)
        .map_err(|error| {
            eprintln!(
                "tightbeam: diagnostic response read failed ({:?})",
                error.kind()
            );
            "diagnostic_response_unavailable".to_owned()
        })?;
    if encoded.len() > 4096 {
        return Err("diagnostic_response_limit".to_owned());
    }
    let json: Value = serde_json::from_str(&encoded).map_err(|error| {
        eprintln!(
            "tightbeam: diagnostic response is not valid JSON ({})",
            json_error_position(&error)
        );
        "diagnostic_response_invalid".to_owned()
    })?;
    if !(200..300).contains(&status) {
        return Err(match json["error"]["code"].as_str().unwrap_or("") {
            "unauthorized"
            | "incompatible_cli"
            | "invalid_diagnostic_request"
            | "diagnostic_snapshot_timeout"
            | "diagnostic_unavailable"
            | "diagnostic_response_limit" => json["error"]["code"].as_str().unwrap().to_owned(),
            _ => "diagnostic_response_invalid".to_owned(),
        });
    }
    json.get("result")
        .cloned()
        .map(Some)
        .ok_or_else(|| "diagnostic_response_invalid".to_owned())
}

fn artifact_upload_file(request: &RequestSpec) -> Result<Option<fs::File>, String> {
    if request.path != "/agent/dispatch" {
        return Ok(None);
    }
    let Ok(body) = serde_json::from_str::<Value>(&request.body_json) else {
        return Ok(None);
    };
    let params = &body["params"];
    if body["verb"] != "artifact-record" || params.get("contentBase64").is_some() {
        return Ok(None);
    }
    let Some(path) = params["originPath"].as_str() else {
        return Ok(None);
    };
    let path = Path::new(path);
    if !path.is_absolute() && path.to_string_lossy().contains(':') {
        return Ok(None);
    }
    let metadata = match fs::metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(format!("could not inspect artifact file: {error}")),
    };
    if metadata.is_dir() {
        return Err("artifact origin is a directory; record a file or package the directory into an archive file".to_owned());
    }
    if !metadata.is_file() {
        return Err("artifact origin must be a regular file".to_owned());
    }
    fs::File::open(path)
        .map(Some)
        .map_err(|error| format!("could not open artifact file: {error}"))
}

fn send_to_with_timeout(
    endpoint: &Endpoint,
    request: &RequestSpec,
    timeout: Option<Duration>,
) -> Result<Option<Value>, String> {
    send_to_with_attempt_state(
        endpoint,
        request,
        GatewayBudget::Explicit(timeout),
        &Mutex::default(),
    )
}

fn send_to_with_attempt_state(
    endpoint: &Endpoint,
    request: &RequestSpec,
    budget: GatewayBudget,
    state: &Mutex<DeadlineAttempt>,
) -> Result<Option<Value>, String> {
    let artifact_upload = artifact_upload_file(request)?;
    let tune = is_tune(request);
    let presentation = if tune {
        FailurePresentation::Tune
    } else {
        FailurePresentation::Ordinary
    };
    // Consume an explicit Doctor destination before measuring the actual
    // transport attempt. Ordinary calls use the same resolved CLI base dir as
    // the rest of the local projection cache.
    let receipt_base = receipt_base(request);
    let method = if request.path == "/version" {
        "GET"
    } else {
        "POST"
    };
    let gateway = gateway_request_with_budget(method, endpoint, request.path, budget);
    let gateway = {
        let mut state = state.lock().expect("gateway attempt lock");
        if state.expired {
            return Err("gateway request timed out before transmission".to_owned());
        }
        state.attempt = crate::attempt_diagnostic::observation::begin_gateway_attempt(
            request.attempt_context,
            method,
            request.path,
            budget,
        )
        .map(Arc::new);
        crate::attempt_diagnostic::observation::attach_request_id(gateway, state.attempt.as_deref())
    };
    let call = if method == "GET" {
        gateway.call()
    } else if let Some(file) = artifact_upload {
        let metadata = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(&request.body_json);
        gateway
            .set("content-type", "application/octet-stream")
            .set("x-tightbeam-artifact-record", &metadata)
            .send(file)
    } else {
        gateway
            .set("content-type", "application/json")
            .send_string(&request.body_json)
    };

    let (status, response) = match call {
        Ok(response) => (response.status(), response),
        Err(ureq::Error::Status(status, response)) => (status, response),
        Err(ureq::Error::Transport(error)) => {
            let mut state = state.lock().expect("gateway attempt lock");
            if let Some(attempt) = state.attempt.take() {
                state.completed_failure = Some(attempt.fail_transport(&error, &receipt_base));
            }
            let attempt = state.completed_failure.as_ref().map(|item| item.render());
            return Err(transport_failure_with_attempt(
                &error,
                attempt,
                presentation,
            ));
        }
    };
    if let Some(attempt) = state.lock().expect("gateway attempt lock").attempt.as_mut() {
        Arc::get_mut(attempt)
            .expect("attempt has not reached response decoding")
            .observe_response(&response);
    }
    let encoded = match read_dispatch_body(response) {
        Ok(encoded) => encoded,
        Err(error) => {
            let mut state = state.lock().expect("gateway attempt lock");
            if let Some(attempt) = state.attempt.take() {
                state.completed_failure = Some(attempt.fail_body(&error, &receipt_base));
            }
            let attempt = state.completed_failure.as_ref().map(|item| item.render());
            return Err(unreadable_response_with_attempt(
                status,
                &error,
                attempt,
                presentation,
            ));
        }
    };
    // Keep the attempt in shared state until the caller accepts the result.
    // Response decoding reads it without taking responsibility for a receipt.
    let attempt = state.lock().expect("gateway attempt lock").attempt.clone();
    let completed = attempt
        .as_ref()
        .map(|attempt| attempt.complete_response(status, &encoded));
    let attempt_render = completed.as_ref().map(|completed| completed.render());
    if !(200..300).contains(&status) && tune {
        return Err(tune_refusal_json_with_attempt(
            status,
            &encoded,
            attempt_render,
        ));
    }
    // /version is a plain discovery object, not a dispatch result envelope.
    if request.path == "/version" && (200..300).contains(&status) {
        return serde_json::from_str(&encoded)
            .map(Some)
            .map_err(|error| match attempt_render {
                Some(attempt) => undecodable_response_with_attempt(
                    status,
                    &encoded,
                    &error,
                    Some(attempt),
                    FailurePresentation::Ordinary,
                ),
                None => undecodable_response_with_attempt(
                    status,
                    &encoded,
                    &error,
                    None,
                    FailurePresentation::Ordinary,
                ),
            });
    }
    parse_response_with_attempt(status, &encoded, attempt_render)
}

fn read_dispatch_body(response: ureq::Response) -> std::io::Result<String> {
    // Dispatch lists have no fixed size ceiling. Keep the response reader's
    // framing/deadlines and propagate incomplete-body errors before parsing.
    // Like ureq's into_string (without its optional charset feature), retain
    // lossy UTF-8 decoding. This still materializes the full body and JSON.
    let mut bytes = Vec::new();
    response.into_reader().read_to_end(&mut bytes)?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

/// Read from the verb the body actually names, not from a substring of it: any other
/// field that happened to contain `"verb":"tune"` would otherwise re-route the reply.
fn is_tune(request: &RequestSpec) -> bool {
    serde_json::from_str::<Value>(&request.body_json)
        .ok()
        .and_then(|body| {
            body.get("verb")
                .and_then(Value::as_str)
                .map(|verb| verb == "tune")
        })
        .unwrap_or(false)
}

/// `tune` refusals are one JSON object on stderr, the whole error envelope flattened
/// with `ok: false`. Undecodable replies keep that shape so a caller parsing tune output
/// never meets prose in its place.
fn tune_refusal_json(status: u16, encoded: &str) -> String {
    let parsed: Value = match serde_json::from_str(encoded) {
        Ok(parsed) => parsed,
        Err(error) => return machine_line(flattened(undecodable_error(status, encoded, &error))),
    };
    let error = parsed.get("error").unwrap_or(&parsed);
    let mut refusal = match error.as_object() {
        Some(fields) => redact_fields(fields),
        None => {
            let mut fields = serde_json::Map::new();
            fields.insert("body".to_owned(), redact_value(&parsed));
            fields
        }
    };
    refusal.insert("ok".to_owned(), Value::Bool(false));
    refusal.insert("httpStatus".to_owned(), Value::from(status));

    serde_json::to_string(&Value::Object(refusal)).expect("JSON value serializes")
}

pub(crate) fn gateway_request(
    method: &str,
    endpoint: &Endpoint,
    path: &str,
    timeout: Option<Duration>,
) -> ureq::Request {
    gateway_request_with_budget(method, endpoint, path, GatewayBudget::Explicit(timeout))
}

pub(crate) fn gateway_request_with_budget(
    method: &str,
    endpoint: &Endpoint,
    path: &str,
    budget: GatewayBudget,
) -> ureq::Request {
    // Gateway exchanges are single attempts. Redirects can change the target
    // after identity-bearing headers have been attached, so leave them to the
    // caller as an ordinary HTTP response.
    let mut builder = ureq::AgentBuilder::new().redirects(0);
    if let Some(timeout) = budget.request() {
        let connect_timeout = budget.connect();
        let lookup_deadline = Instant::now() + connect_timeout;
        builder = builder
            .timeout(timeout)
            .timeout_connect(connect_timeout)
            .resolver(move |netloc: &str| {
                use std::net::ToSocketAddrs as _;
                let netloc = netloc.to_owned();
                crate::lease::until(lookup_deadline, move |_| {
                    netloc.to_socket_addrs().map(Iterator::collect)
                })
                .unwrap_or_else(|()| {
                    Err(std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        "DNS lookup timed out",
                    ))
                })
            });
    }
    let request = builder
        .build()
        .request(method, &format!("{}{path}", endpoint.base))
        .set("authorization", &format!("Bearer {}", endpoint.token))
        .set("x-tightbeam-cli-version", env!("CARGO_PKG_VERSION"));
    if path == "/agent/terminal" {
        request.set("x-tightbeam-terminal-version", "1")
    } else {
        request
    }
}

/// Several sites across four modules produce this phrase and tests assert on it, so
/// reword it everywhere or nowhere. No code branches on it.
fn ceremony_expired() -> String {
    "gateway request refused because the onboarding lease expired".to_owned()
}

/// Every gateway failure the CLI reports carries two readings. Its first line is the
/// sentence a person acts on; a line of its own, the last one unless a caller appends
/// later context on further lines, is one JSON object beginning `{"ok":false` for a
/// script. That object keeps the HTTP status and the gateway's whole `error`
/// envelope (code, message, requestId, diagnostic and any other field), so nothing the
/// gateway said is lost to the rendering. A reply that could not be read or decoded
/// names that as its own code and keeps a bounded, redacted copy of what arrived.
/// Errors raised by the CLI itself, before any request, stay plain prose.
pub(crate) fn parse_response(status: u16, encoded: &str) -> Result<Option<Value>, String> {
    let json: Value = match serde_json::from_str(encoded) {
        Ok(json) => json,
        Err(error) => return Err(undecodable_response(status, encoded, &error)),
    };

    if !(200..300).contains(&status) {
        return Err(refused_response(status, &json));
    }

    // A 2xx whose body still carries an error is a failure: the status must not be the
    // only thing a caller reads.
    if json.get("error").is_some_and(|error| !error.is_null()) {
        return Err(refused_response(status, &json));
    }

    // The third outcome (202). It is not a result: the verb HALTED and its
    // decision-request is open, so returning Ok here would exit 0 and tell an
    // agent the action happened. It is not the error envelope either, so it
    // needs its own branch or it falls through to `result` -- absent -- and
    // becomes a silent success. Rendered like a refusal because that is what
    // the caller must do about it: the action did not take effect. Its machine
    // line carries `decisionPending`, never `error`, so it stays distinct.
    if let Some(pending) = json.get("decisionPending") {
        let id = pending
            .get("decisionRequestId")
            .and_then(Value::as_str)
            .unwrap_or("undefined");
        let message = pending
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("this action needs an owner decision");
        let mut machine = serde_json::Map::new();
        machine.insert("httpStatus".to_owned(), Value::from(status));
        machine.insert("decisionPending".to_owned(), redact_value(pending));
        return Err(two_readings(
            format!("decision_pending: {message} ({id})"),
            machine,
        ));
    }

    Ok(json.get("result").cloned())
}

/// A non-2xx reply to a route outside the dispatch envelope, in the same two readings.
pub(crate) fn status_failure(status: u16, response: ureq::Response) -> String {
    let encoded = match response.into_string() {
        Ok(encoded) => encoded,
        Err(error) => return unreadable_response(status, &error),
    };
    match serde_json::from_str(&encoded) {
        Ok(json) => refused_response(status, &json),
        Err(error) => undecodable_response(status, &encoded, &error),
    }
}

fn refused_response(status: u16, json: &Value) -> String {
    let mut machine = serde_json::Map::new();
    machine.insert("httpStatus".to_owned(), Value::from(status));
    let human = match json.get("error") {
        Some(Value::Object(fields)) => {
            let fields = redact_fields(fields);
            let human = refusal_sentence(status, &fields);
            machine.insert("error".to_owned(), Value::Object(fields));
            human
        }
        _ => {
            let body = redact_value(json);
            let human = format!(
                "gateway answered HTTP {status} without an error object: {}",
                bounded_body(&body.to_string())
            );
            machine.insert("body".to_owned(), body);
            human
        }
    };
    two_readings(human, machine)
}

fn refusal_sentence(status: u16, fields: &serde_json::Map<String, Value>) -> String {
    let text = |key: &str| {
        fields
            .get(key)
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
    };
    let code = match text("code") {
        Some(code) => code.to_owned(),
        None => format!("HTTP {status} error without a code"),
    };
    let rendered = match text("message") {
        Some(message) if code == "model_apply_failed" || code == "model_unavailable" => {
            message.to_owned()
        }
        Some(message) => format!("{code}: {message}"),
        None => code,
    };
    let rendered = match fields.get("offeredOptions") {
        Some(Value::Array(options)) if !options.is_empty() => {
            format!("{rendered}\n{}", Value::Array(options.clone()))
        }
        _ => rendered,
    };
    match text("requestId") {
        Some(request_id) => format!("{rendered} ({request_id})"),
        None => rendered,
    }
}

fn undecodable_response(status: u16, encoded: &str, error: &serde_json::Error) -> String {
    let fields = undecodable_error(status, encoded, error);
    let human = format!(
        "gateway reply (HTTP {status}) is not JSON: {error}; received: {}",
        fields["error"]["body"].as_str().unwrap_or_default()
    );
    two_readings(human, fields)
}

fn undecodable_error(
    status: u16,
    encoded: &str,
    error: &serde_json::Error,
) -> serde_json::Map<String, Value> {
    let mut detail = serde_json::Map::new();
    detail.insert("code".to_owned(), Value::from("response_undecodable"));
    detail.insert("message".to_owned(), Value::from(error.to_string()));
    detail.insert("line".to_owned(), Value::from(error.line()));
    detail.insert("column".to_owned(), Value::from(error.column()));
    detail.insert("bodyBytes".to_owned(), Value::from(encoded.len()));
    detail.insert("body".to_owned(), Value::from(bounded_body(encoded)));
    let mut fields = serde_json::Map::new();
    fields.insert("httpStatus".to_owned(), Value::from(status));
    fields.insert("error".to_owned(), Value::Object(detail));
    fields
}

pub(crate) fn unreadable_response(status: u16, error: &std::io::Error) -> String {
    let fields = unreadable_error(status, error);
    let message = fields["error"]["message"]
        .as_str()
        .expect("unreadable error has a message");
    two_readings(
        format!("gateway reply (HTTP {status}) could not be read: {message}"),
        fields,
    )
}

fn unreadable_error(status: u16, error: &std::io::Error) -> serde_json::Map<String, Value> {
    let mut detail = serde_json::Map::new();
    detail.insert("code".to_owned(), Value::from("response_unreadable"));
    detail.insert(
        "message".to_owned(),
        Value::from(redact_body(&error.to_string())),
    );
    detail.insert(
        "kind".to_owned(),
        Value::from(format!("{:?}", error.kind())),
    );
    let mut fields = serde_json::Map::new();
    fields.insert("httpStatus".to_owned(), Value::from(status));
    fields.insert("error".to_owned(), Value::Object(detail));
    fields
}

/// No status: the request never got a reply.
pub(crate) fn transport_failure(error: &ureq::Transport) -> String {
    transport_failure_parts(&format!("{:?}", error.kind()), &error.to_string())
}

fn transport_failure_parts(kind: &str, raw_message: &str) -> String {
    let message = redact_body(raw_message);
    let mut detail = serde_json::Map::new();
    detail.insert("code".to_owned(), Value::from("transport_failed"));
    detail.insert("kind".to_owned(), Value::from(kind));
    detail.insert("message".to_owned(), Value::from(message.clone()));
    let mut fields = serde_json::Map::new();
    fields.insert("error".to_owned(), Value::Object(detail));
    two_readings(message, fields)
}

/// Parse and render a response with a read-only view of the completed CLI attempt.
/// Existing callers keep using `parse_response`; Timeout B owns the later call-site
/// handoff after this renderer API has been frozen.
pub(crate) fn parse_response_with_attempt(
    status: u16,
    encoded: &str,
    attempt: Option<AttemptRender<'_>>,
) -> Result<Option<Value>, String> {
    if attempt.is_none() {
        return parse_response(status, encoded);
    }

    let json: Value = match serde_json::from_str(encoded) {
        Ok(json) => json,
        Err(error) => {
            return Err(undecodable_response_with_attempt(
                status,
                encoded,
                &error,
                attempt,
                FailurePresentation::Ordinary,
            ));
        }
    };

    if !(200..300).contains(&status) {
        return Err(refused_response_with_attempt(status, &json, attempt));
    }

    if json.get("error").is_some_and(|error| !error.is_null()) {
        return Err(refused_response_with_attempt(status, &json, attempt));
    }

    if let Some(pending) = json.get("decisionPending") {
        let redacted_pending = redact_value(pending);
        let id = redacted_pending
            .get("decisionRequestId")
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .to_owned();
        let message = pending
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("this action needs an owner decision")
            .to_owned();
        let mut machine = serde_json::Map::new();
        machine.insert("httpStatus".to_owned(), Value::from(status));
        machine.insert("decisionPending".to_owned(), redacted_pending);
        insert_attempt(&mut machine, attempt);
        return Err(two_readings(
            human_with_attempt(format!("decision_pending: {message} ({id})"), attempt),
            machine,
        ));
    }

    Ok(json.get("result").cloned())
}

/// Render a tune refusal as one flattened JSON object while preserving a colliding
/// upstream `attempt` object under `upstreamError` before adding the local attempt.
pub(crate) fn tune_refusal_json_with_attempt(
    status: u16,
    encoded: &str,
    attempt: Option<AttemptRender<'_>>,
) -> String {
    if attempt.is_none() {
        return tune_refusal_json(status, encoded);
    }

    let mut refusal = match serde_json::from_str::<Value>(encoded) {
        Ok(parsed) => match parsed.get("error").unwrap_or(&parsed) {
            Value::Object(fields) => redact_fields(fields),
            other => {
                let mut fields = serde_json::Map::new();
                fields.insert("body".to_owned(), redact_value(other));
                fields
            }
        },
        Err(error) => flattened(undecodable_error(status, encoded, &error)),
    };

    let local_attempt = attempt.expect("checked above");
    if refusal.contains_key("attempt") {
        let upstream_error = Value::Object(refusal.clone());
        refusal.insert("upstreamError".to_owned(), upstream_error);
    }
    refusal.insert("attempt".to_owned(), attempt_projection(local_attempt));
    refusal.insert("ok".to_owned(), Value::Bool(false));
    refusal.insert("httpStatus".to_owned(), Value::from(status));
    serde_json::to_string(&Value::Object(refusal)).expect("JSON value serializes")
}

pub(crate) fn transport_failure_with_attempt(
    error: &ureq::Transport,
    attempt: Option<AttemptRender<'_>>,
    presentation: FailurePresentation,
) -> String {
    if attempt.is_none() && matches!(presentation, FailurePresentation::Ordinary) {
        return transport_failure(error);
    }

    let detail = serde_json::json!({
        "code": "transport_failed",
        "kind": format!("{:?}", error.kind()),
        "message": error.to_string(),
    });
    let mut fields = serde_json::Map::new();
    fields.insert("error".to_owned(), redact_value(&detail));
    if let Some(attempt) = attempt {
        insert_attempt(&mut fields, Some(attempt));
        match presentation {
            FailurePresentation::Ordinary => {
                two_readings(human_with_attempt(error.to_string(), Some(attempt)), fields)
            }
            FailurePresentation::Tune => machine_line(flattened(fields)),
        }
    } else {
        match presentation {
            FailurePresentation::Ordinary => two_readings(error.to_string(), fields),
            FailurePresentation::Tune => machine_line(flattened(fields)),
        }
    }
}

pub(crate) fn unreadable_response_with_attempt(
    status: u16,
    error: &std::io::Error,
    attempt: Option<AttemptRender<'_>>,
    presentation: FailurePresentation,
) -> String {
    if attempt.is_none() && matches!(presentation, FailurePresentation::Ordinary) {
        return unreadable_response(status, error);
    }

    let mut fields = unreadable_error(status, error);
    match attempt {
        Some(attempt) => {
            insert_attempt(&mut fields, Some(attempt));
            match presentation {
                FailurePresentation::Ordinary => two_readings(
                    human_with_attempt(
                        format!("gateway reply (HTTP {status}) could not be read: {error}"),
                        Some(attempt),
                    ),
                    fields,
                ),
                FailurePresentation::Tune => machine_line(flattened(fields)),
            }
        }
        None => match presentation {
            FailurePresentation::Ordinary => two_readings(
                format!("gateway reply (HTTP {status}) could not be read: {error}"),
                fields,
            ),
            FailurePresentation::Tune => machine_line(flattened(fields)),
        },
    }
}

pub(crate) fn undecodable_response_with_attempt(
    status: u16,
    encoded: &str,
    error: &serde_json::Error,
    attempt: Option<AttemptRender<'_>>,
    presentation: FailurePresentation,
) -> String {
    if attempt.is_none() && matches!(presentation, FailurePresentation::Ordinary) {
        return undecodable_response(status, encoded, error);
    }

    let mut fields = undecodable_error(status, encoded, error);
    if let Some(Value::Object(detail)) = fields.get_mut("error") {
        detail.insert(
            "message".to_owned(),
            Value::from(redact_body(&error.to_string())),
        );
    }
    match attempt {
        Some(attempt) => {
            insert_attempt(&mut fields, Some(attempt));
            let human =
                format!("gateway reply (HTTP {status}) is not JSON: {error}; received: {encoded}");
            match presentation {
                FailurePresentation::Ordinary => {
                    two_readings(human_with_attempt(human, Some(attempt)), fields)
                }
                FailurePresentation::Tune => machine_line(flattened(fields)),
            }
        }
        None => match presentation {
            FailurePresentation::Ordinary => undecodable_response(status, encoded, error),
            FailurePresentation::Tune => machine_line(flattened(fields)),
        },
    }
}

pub(crate) fn status_failure_with_attempt(
    status: u16,
    encoded: &str,
    attempt: Option<AttemptRender<'_>>,
) -> String {
    match serde_json::from_str(encoded) {
        Ok(json) => refused_response_with_attempt(status, &json, attempt),
        Err(error) => undecodable_response_with_attempt(
            status,
            encoded,
            &error,
            attempt,
            FailurePresentation::Ordinary,
        ),
    }
}

fn refused_response_with_attempt(
    status: u16,
    json: &Value,
    attempt: Option<AttemptRender<'_>>,
) -> String {
    if attempt.is_none() {
        return refused_response(status, json);
    }

    let mut fields = serde_json::Map::new();
    fields.insert("httpStatus".to_owned(), Value::from(status));
    let human = match json.get("error") {
        Some(Value::Object(upstream)) => {
            let human = refusal_sentence(status, upstream);
            fields.insert("error".to_owned(), Value::Object(redact_fields(upstream)));
            human
        }
        _ => {
            let body = redact_value(json);
            let human = format!(
                "gateway answered HTTP {status} without an error object: {}",
                json
            );
            fields.insert("body".to_owned(), body);
            human
        }
    };
    insert_attempt(&mut fields, attempt);
    two_readings(human_with_attempt(human, attempt), fields)
}

fn insert_attempt(fields: &mut serde_json::Map<String, Value>, attempt: Option<AttemptRender<'_>>) {
    if let Some(attempt) = attempt {
        fields.insert("attempt".to_owned(), attempt_projection(attempt));
    }
}

fn attempt_projection(attempt: AttemptRender<'_>) -> Value {
    let mut fields = serde_json::Map::new();
    fields.insert(
        "requestId".to_owned(),
        Value::from(attempt.request_id.as_str()),
    );
    fields.insert(
        "operation".to_owned(),
        Value::from(attempt.transport_operation.as_str()),
    );
    fields.insert(
        "listenerGeneration".to_owned(),
        attempt
            .listener_generation
            .map_or(Value::Null, |generation| Value::from(generation.as_str())),
    );
    fields.insert(
        "diagnostic".to_owned(),
        attempt
            .diagnostic
            .map_or(Value::Null, |diagnostic| diagnostic_projection(diagnostic)),
    );
    fields.insert(
        "receipt".to_owned(),
        Value::from(receipt_name(attempt.receipt)),
    );
    Value::Object(fields)
}

fn diagnostic_projection(diagnostic: &FailureDiagnostic) -> Value {
    let (timeout_source, budget_ms) = match diagnostic.timeout() {
        TimeoutBudget::None => ("none", Value::Null),
        TimeoutBudget::OtpDbCall { budget_ms } => ("otp_db_call", Value::from(budget_ms)),
        TimeoutBudget::SqliteBusy { budget_ms } => ("sqlite_busy", Value::from(budget_ms)),
        TimeoutBudget::CliConnect { budget_ms } => ("cli_connect", Value::from(budget_ms)),
        TimeoutBudget::CliRequest { budget_ms } => ("cli_request", Value::from(budget_ms)),
    };
    let mut fields = serde_json::Map::new();
    fields.insert(
        "code".to_owned(),
        Value::from(diagnostic_code(diagnostic.code())),
    );
    fields.insert(
        "operation".to_owned(),
        Value::from(diagnostic_operation(diagnostic.operation())),
    );
    fields.insert(
        "cause".to_owned(),
        diagnostic
            .cause()
            .map_or(Value::Null, |cause| Value::from(cause_name(cause))),
    );
    fields.insert("elapsedMs".to_owned(), Value::from(diagnostic.elapsed_ms()));
    fields.insert("timeoutSource".to_owned(), Value::from(timeout_source));
    fields.insert("budgetMs".to_owned(), budget_ms);
    fields.insert(
        "gatewayAccepted".to_owned(),
        match diagnostic.gateway_accepted() {
            GatewayAccepted::Yes => Value::Bool(true),
            GatewayAccepted::No => Value::Bool(false),
            GatewayAccepted::Unknown => Value::from("unknown"),
        },
    );
    fields.insert(
        "effectKind".to_owned(),
        Value::from(effect_kind_name(diagnostic.effect_kind())),
    );
    fields.insert(
        "effectState".to_owned(),
        Value::from(effect_state_name(diagnostic.effect_state())),
    );
    fields.insert(
        "action".to_owned(),
        Value::from(action_name(diagnostic.action())),
    );
    Value::Object(fields)
}

fn diagnostic_code(code: DiagnosticCode) -> &'static str {
    match code {
        DiagnosticCode::DbTimeout => "db_timeout",
        DiagnosticCode::GatewayUnavailable => "gateway_unavailable",
        DiagnosticCode::GatewayTransportUncertain => "gateway_transport_uncertain",
    }
}

fn diagnostic_operation(operation: DiagnosticOperation) -> String {
    match operation {
        DiagnosticOperation::Transport(operation) => operation.as_str().to_owned(),
        DiagnosticOperation::Database(operation) => operation.as_str().to_owned(),
    }
}

fn cause_name(cause: AttemptCause) -> &'static str {
    match cause {
        AttemptCause::DbCallerTimeout => "db_caller_timeout",
        AttemptCause::DnsFailed => "dns_failed",
        AttemptCause::ConnectRefused => "connect_refused",
        AttemptCause::ConnectTimeout => "connect_timeout",
        AttemptCause::RequestTimeout => "request_timeout",
        AttemptCause::ConnectionReset => "connection_reset",
        AttemptCause::TransportFailed => "transport_failed",
    }
}

fn effect_kind_name(kind: EffectKind) -> &'static str {
    match kind {
        EffectKind::Read => "read",
        EffectKind::Write => "write",
        EffectKind::Schema => "schema",
    }
}

fn effect_state_name(state: EffectState) -> &'static str {
    match state {
        EffectState::None => "none",
        EffectState::Known => "known",
        EffectState::Unknown => "unknown",
    }
}

fn action_name(action: Action) -> &'static str {
    match action {
        Action::RetrySafe => "retry_safe",
        Action::RetrySameIdempotencyKey => "retry_same_idempotency_key",
        Action::DoNotRetryReport => "do_not_retry_report",
    }
}

fn receipt_name(receipt: ReceiptAvailability) -> &'static str {
    match receipt {
        ReceiptAvailability::NotApplicable => "not_applicable",
        ReceiptAvailability::Recorded => "recorded",
        ReceiptAvailability::Unavailable(_) => "unavailable",
    }
}

fn human_with_attempt(human: String, attempt: Option<AttemptRender<'_>>) -> String {
    let Some(attempt) = attempt else {
        return human;
    };
    let human = bounded_body(&human)
        .replace('\r', "\\r")
        .replace('\n', "\\n");
    let mut rendered = format!(
        "{human}; attempt requestId={} operation={} listenerGeneration={} receipt={}",
        attempt.request_id.as_str(),
        attempt.transport_operation.as_str(),
        attempt
            .listener_generation
            .map_or("unknown", |generation| generation.as_str()),
        receipt_name(attempt.receipt)
    );
    if let Some(diagnostic) = attempt.diagnostic {
        let (timeout_source, budget_ms) = match diagnostic.timeout() {
            TimeoutBudget::None => ("none", "null".to_owned()),
            TimeoutBudget::OtpDbCall { budget_ms } => ("otp_db_call", budget_ms.to_string()),
            TimeoutBudget::SqliteBusy { budget_ms } => ("sqlite_busy", budget_ms.to_string()),
            TimeoutBudget::CliConnect { budget_ms } => ("cli_connect", budget_ms.to_string()),
            TimeoutBudget::CliRequest { budget_ms } => ("cli_request", budget_ms.to_string()),
        };
        let cause = diagnostic.cause().map_or("unknown", cause_name);
        let accepted = match diagnostic.gateway_accepted() {
            GatewayAccepted::Yes => "true",
            GatewayAccepted::No => "false",
            GatewayAccepted::Unknown => "unknown",
        };
        rendered.push_str(&format!(
            "; diagnostic code={} operation={} cause={} elapsedMs={} timeoutSource={} budgetMs={} gatewayAccepted={} effectKind={} effectState={} action={}",
            diagnostic_code(diagnostic.code()),
            diagnostic_operation(diagnostic.operation()),
            cause,
            diagnostic.elapsed_ms(),
            timeout_source,
            budget_ms,
            accepted,
            effect_kind_name(diagnostic.effect_kind()),
            effect_state_name(diagnostic.effect_state()),
            action_name(diagnostic.action())
        ));
        rendered.push_str("; ");
        rendered.push_str(match diagnostic.action() {
            Action::RetrySafe => "retry is safe",
            Action::RetrySameIdempotencyKey => "retry only with the same idempotency key",
            Action::DoNotRetryReport => "do not retry; report request ID",
        });
        if matches!(diagnostic.action(), Action::DoNotRetryReport) {
            rendered.push(' ');
            rendered.push_str(attempt.request_id.as_str());
        }
    } else {
        rendered.push_str("; diagnostic=unknown");
    }
    if let ReceiptAvailability::Unavailable(failure) = attempt.receipt {
        rendered.push_str("; diagnosticReceipt=unavailable");
        if let Some(failure) = failure {
            rendered.push_str(&format!(" cause={}", failure.step));
            if let Some(kind) = failure.kind {
                rendered.push_str(&format!(" errorKind={kind:?}"));
            }
        }
    }
    rendered
}

/// The tune shape: the `error` object's fields at the top level beside the status.
fn flattened(mut fields: serde_json::Map<String, Value>) -> serde_json::Map<String, Value> {
    if let Some(Value::Object(error)) = fields.remove("error") {
        fields.extend(error);
    }
    fields
}

fn two_readings(human: String, machine: serde_json::Map<String, Value>) -> String {
    format!("{human}\n{}", machine_line(machine))
}

fn machine_line(mut machine: serde_json::Map<String, Value>) -> String {
    machine.insert("ok".to_owned(), Value::Bool(false));
    serde_json::to_string(&Value::Object(machine)).expect("JSON value serializes")
}

const BODY_LIMIT: usize = 2048;

/// What arrived, cut to a bound on a character boundary, with its secret material
/// masked by `redact_body`. A reply the CLI could not decode was not shaped by the
/// gateway's own redaction, so its copy is masked here.
fn bounded_body(encoded: &str) -> String {
    let redacted = redact_body(encoded);
    if redacted.len() <= BODY_LIMIT {
        return redacted;
    }
    let mut end = BODY_LIMIT;
    while !redacted.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}...[truncated]", &redacted[..end])
}

const STRING_LIMIT: usize = 8192;
const LIST_LIMIT: usize = 100;

/// A decoded reply as the machine line keeps it. A reply need not come from the
/// gateway (a proxy can answer too), so its values get the gateway's own treatment
/// from `Tightbeam.ErrorDiagnostic`: a secret-named field's value is replaced, text
/// is masked by `redact_body`, and a string or list past the gateway's bounds is cut
/// with a marker naming what was left out. Every other field is kept as it arrived.
fn redact_value(value: &Value) -> Value {
    match value {
        Value::String(text) => bounded_string(redact_body(text)),
        Value::Array(items) => {
            let mut kept: Vec<Value> = items.iter().take(LIST_LIMIT).map(redact_value).collect();
            if items.len() > LIST_LIMIT {
                kept.push(serde_json::json!({
                    "$type": "omitted",
                    "reason": "list_limit",
                    "count": items.len() - LIST_LIMIT
                }));
            }
            Value::Array(kept)
        }
        Value::Object(fields) => Value::Object(redact_fields(fields)),
        other => other.clone(),
    }
}

fn redact_fields(fields: &serde_json::Map<String, Value>) -> serde_json::Map<String, Value> {
    fields
        .iter()
        .map(|(key, value)| {
            let kept = if secret_field(key) && !value.is_null() {
                Value::from("[REDACTED:secret_field]")
            } else {
                redact_value(value)
            };
            (key.clone(), kept)
        })
        .collect()
}

/// The field names `Tightbeam.ErrorDiagnostic` treats as secret.
fn secret_field(name: &str) -> bool {
    const EXACT: [&str; 13] = [
        "token",
        "authorization",
        "proxyauthorization",
        "password",
        "passwd",
        "secret",
        "apikey",
        "xapikey",
        "cookie",
        "setcookie",
        "credential",
        "credentials",
        "privatekey",
    ];
    const SUFFIXES: [&str; 5] = ["token", "secret", "password", "apikey", "privatekey"];
    let normalized: String = name
        .chars()
        .filter(|ch| !matches!(ch, '-' | '_' | ' '))
        .collect::<String>()
        .to_lowercase();
    EXACT.contains(&normalized.as_str())
        || SUFFIXES.iter().any(|suffix| normalized.ends_with(suffix))
}

fn bounded_string(text: String) -> Value {
    if text.len() <= STRING_LIMIT {
        return Value::from(text);
    }
    let mut end = STRING_LIMIT;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    serde_json::json!({
        "$type": "truncated_string",
        "prefix": &text[..end],
        "bytes": text.len()
    })
}

/// Secret material masked by the rules and markers of
/// `Tightbeam.ErrorDiagnostic.redact_text/1`: private-key blocks, secret-named
/// assignments (`password=`, `"token": "..."`, `Cookie:`, `Authorization: Basic ...`),
/// URL userinfo, and bearer or token-prefixed credentials. The text around each
/// marker keeps its wording and layout.
fn redact_body(text: &str) -> String {
    let text = redact_private_keys(text);
    let text = redact_assignments(&text);
    let text = redact_userinfo(&text);
    redact_tokens(&text)
}

fn redact_private_keys(text: &str) -> String {
    const BEGIN: &str = "-----BEGIN ";
    const END: &str = "-----END ";
    let mut redacted = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find(BEGIN) {
        let after = &rest[start + BEGIN.len()..];
        let Some(header) = private_key_label(after) else {
            redacted.push_str(&rest[..start + BEGIN.len()]);
            rest = after;
            continue;
        };
        redacted.push_str(&rest[..start]);
        redacted.push_str("[REDACTED:private_key]");
        // An unterminated block is masked to the end of the text.
        let body = &after[header..];
        let mut from = 0;
        rest = "";
        while let Some(found) = body[from..].find(END) {
            let label = from + found + END.len();
            if let Some(footer) = private_key_label(&body[label..]) {
                rest = &body[label + footer..];
                break;
            }
            from = label;
        }
    }
    redacted.push_str(rest);
    redacted
}

/// The length of `[A-Z0-9 ]*PRIVATE KEY-----` at the start of `text`, if it is there.
fn private_key_label(text: &str) -> Option<usize> {
    let label = text
        .bytes()
        .take_while(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || *byte == b' ')
        .count();
    (text[..label].ends_with("PRIVATE KEY") && text[label..].starts_with("-----"))
        .then_some(label + "-----".len())
}

fn is_word_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

// `\s` as the gateway's regexes read it.
fn is_space_byte(byte: u8) -> bool {
    matches!(byte, b' ' | b'\t' | b'\n' | b'\r' | b'\x0b' | b'\x0c')
}

fn redact_assignments(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut redacted: Vec<u8> = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        let at_boundary = index == 0 || !is_word_byte(bytes[index - 1]);
        if at_boundary {
            if let Some((value_start, value_end)) = secret_assignment(&bytes[index..]) {
                let value = &bytes[index + value_start..index + value_end];
                redacted.extend_from_slice(&bytes[index..index + value_start]);
                redacted.extend_from_slice(&mask_value(value));
                index += value_end;
                continue;
            }
        }
        redacted.push(bytes[index]);
        index += 1;
    }
    // Every cut falls on an ASCII byte, so the text stays UTF-8.
    String::from_utf8(redacted).expect("masking cuts only at ASCII bytes")
}

/// Where the value of a secret assignment starting at `text` begins and ends.
fn secret_assignment(text: &[u8]) -> Option<(usize, usize)> {
    // A `-` stands for a required `-` or `_`, a `?` for an optional one.
    const KEYS: [&str; 14] = [
        "proxy?authorization",
        "authorization",
        "x-api-key",
        "api?key",
        "access?token",
        "refresh?token",
        "id?token",
        "client?secret",
        "private?key",
        "token",
        "password",
        "passwd",
        "secret",
        "cookie",
    ];
    let key = KEYS.iter().find_map(|key| key_length(text, key))?;
    let mut at = key;
    if matches!(text.get(at), Some(b'"' | b'\'')) {
        at += 1;
    }
    at += spaces(&text[at..]);
    let mut separators = Vec::with_capacity(2);
    if text[at..].starts_with(b"=>") {
        separators.push(at + 2);
    }
    if matches!(text.get(at), Some(b':' | b'=')) {
        separators.push(at + 1);
    }
    separators.into_iter().find_map(|separator| {
        let start = separator + spaces(&text[separator..]);
        secret_value(&text[start..]).map(|length| (start, start + length))
    })
}

fn key_length(text: &[u8], key: &str) -> Option<usize> {
    let mut at = 0;
    for expected in key.bytes() {
        let joiner = matches!(text.get(at), Some(b'-' | b'_'));
        match expected {
            b'-' if joiner => at += 1,
            b'-' => return None,
            b'?' if joiner => at += 1,
            b'?' => {}
            _ if text
                .get(at)
                .is_some_and(|byte| byte.to_ascii_lowercase() == expected) =>
            {
                at += 1
            }
            _ => return None,
        }
    }
    Some(at)
}

fn spaces(text: &[u8]) -> usize {
    text.iter().take_while(|byte| is_space_byte(**byte)).count()
}

/// The length of the value the gateway's secret-assignment rule masks, in the order it
/// tries them: an auth scheme and its credential, a quoted string, then a bare word.
fn secret_value(text: &[u8]) -> Option<usize> {
    const REDACTED_MARKER: &[u8] = b"[REDACTED:secret_field]";
    if text.starts_with(REDACTED_MARKER) {
        return Some(REDACTED_MARKER.len());
    }

    let scheme = ["bearer", "basic", "token"].iter().find_map(|scheme| {
        let named = text
            .get(..scheme.len())
            .is_some_and(|word| word.eq_ignore_ascii_case(scheme.as_bytes()));
        if !named {
            return None;
        }
        let gap = spaces(&text[scheme.len()..]);
        let credential_start = scheme.len() + gap;
        let credential_bytes = &text[credential_start..];
        let credential = if credential_bytes.starts_with(REDACTED_MARKER) {
            REDACTED_MARKER.len()
        } else {
            credential_bytes
                .iter()
                .take_while(|byte| !is_space_byte(**byte) && !b",;\"'&}]".contains(*byte))
                .count()
        };
        (gap > 0 && credential > 0).then_some(scheme.len() + gap + credential)
    });
    if scheme.is_some() {
        return scheme;
    }
    match text.first() {
        Some(b'"') => {
            let mut at = 1;
            while at < text.len() {
                match text[at] {
                    b'\\' if at + 1 < text.len() => at += 2,
                    b'"' => return Some(at + 1),
                    _ => at += 1,
                }
            }
            Some(text.len())
        }
        Some(b'\'') => {
            let mut at = 1;
            while at < text.len() {
                match text[at] {
                    b'\\' if at + 1 < text.len() => at += 2,
                    b'\'' => return Some(at + 1),
                    _ => at += 1,
                }
            }
            Some(text.len())
        }
        _ => {
            let length = text
                .iter()
                .take_while(|byte| !is_space_byte(**byte) && !b",;&}]\"'".contains(*byte))
                .count();
            (length > 0).then_some(length)
        }
    }
}

/// A quoted value keeps its quotes and an auth scheme keeps its name, so an echoed
/// JSON body or header line keeps its layout around the marker.
fn mask_value(value: &[u8]) -> Vec<u8> {
    const MARKER: &[u8] = b"[REDACTED:secret_field]";
    if let Some(quote @ (b'"' | b'\'')) = value.first() {
        return [&[*quote][..], MARKER, &[*quote][..]].concat();
    }
    let scheme = value
        .iter()
        .take_while(|byte| byte.is_ascii_alphabetic())
        .count();
    let gap = spaces(&value[scheme..]);
    if gap > 0
        && ["bearer", "basic", "token"]
            .iter()
            .any(|name| value[..scheme].eq_ignore_ascii_case(name.as_bytes()))
    {
        return [&value[..scheme + gap], MARKER].concat();
    }
    MARKER.to_vec()
}

/// `scheme://user:password@` keeps its scheme and loses its userinfo.
fn redact_userinfo(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut redacted = String::with_capacity(text.len());
    let mut copied = 0;
    for (separator, _) in text.match_indices("://") {
        if separator < copied || !has_scheme(&bytes[copied..separator]) {
            continue;
        }
        let authority = separator + 3;
        let user = bytes[authority..]
            .iter()
            .take_while(|byte| !is_space_byte(**byte) && !b"/:@[".contains(*byte))
            .count();
        if user == 0 {
            continue;
        }
        let mut end = authority + user;
        if bytes.get(end) == Some(&b':') {
            end += 1;
            end += bytes[end..]
                .iter()
                .take_while(|byte| !is_space_byte(**byte) && !b"/@".contains(*byte))
                .count();
        }
        if bytes.get(end) != Some(&b'@') {
            continue;
        }
        redacted.push_str(&text[copied..authority]);
        redacted.push_str("[REDACTED:userinfo]@");
        copied = end + 1;
    }
    redacted.push_str(&text[copied..]);
    redacted
}

/// Whether `before` ends in a scheme: a letter at a word boundary, then letters,
/// digits, `+`, `.` or `-`.
fn has_scheme(before: &[u8]) -> bool {
    let scheme_byte = |byte: &u8| byte.is_ascii_alphanumeric() || b"+.-".contains(byte);
    let run = before
        .iter()
        .rev()
        .take_while(|byte| scheme_byte(byte))
        .count();
    let start = before.len() - run;
    (start..before.len())
        .any(|at| before[at].is_ascii_alphabetic() && (at == 0 || !is_word_byte(before[at - 1])))
}

fn redact_tokens(text: &str) -> String {
    const PREFIXES: [&str; 17] = [
        "github_pat_",
        "gho_",
        "ghp_",
        "ghu_",
        "ghs_",
        "ghr_",
        "sk-",
        "sk_",
        "xoxa-",
        "xoxb-",
        "xoxp-",
        "xoxr-",
        "xoxs-",
        "tbc_",
        "tbs_",
        "tbt_",
        "tbp_",
    ];
    let token_char = |ch: char| ch.is_ascii_alphanumeric() || ch == '_' || ch == '-';
    let mut redacted = String::with_capacity(text.len());
    let mut index = 0;
    while index < text.len() {
        let rest = &text[index..];
        let at_boundary = text[..index].chars().next_back().map_or(true, |before| {
            !(before.is_ascii_alphanumeric() || before == '_')
        });
        let prefix = PREFIXES
            .iter()
            .find(|prefix| at_boundary && rest.starts_with(**prefix));
        if let Some(prefix) = prefix {
            let value = rest[prefix.len()..]
                .find(|ch: char| !token_char(ch))
                .unwrap_or(rest.len() - prefix.len());
            if value >= 8 {
                redacted.push_str("[REDACTED:token]");
                index += prefix.len() + value;
                continue;
            }
        }
        if at_boundary
            && rest
                .get(..7)
                .is_some_and(|scheme| scheme.eq_ignore_ascii_case("bearer "))
        {
            let token = rest[7..]
                .find(|ch: char| ch.is_whitespace() || ch == '"' || ch == '\'')
                .unwrap_or(rest.len() - 7);
            // A value an earlier rule already masked keeps its own marker.
            if token >= 12 && !rest[7..].starts_with("[REDACTED:") {
                redacted.push_str(&rest[..7]);
                redacted.push_str("[REDACTED:token]");
                index += 7 + token;
                continue;
            }
        }
        let ch = rest.chars().next().expect("index is inside text");
        redacted.push(ch);
        index += ch.len_utf8();
    }
    redacted
}

pub fn run(command: Command) -> Result<(), String> {
    if let Command::DecisionWatch { owner } = command {
        return crate::session_connect::run_decision_watch(owner);
    }

    if let Command::SessionConnect {
        identity,
        session_key,
    } = command
    {
        return crate::session_connect::run(session_key, identity);
    }

    // Keep the current target's local first-user bootstrap exception and its
    // session-only ToolCallObserved behavior when entering the shared dispatcher.
    let session_identity = requires_session_discovery(&command);
    let command_started = Instant::now();
    // A ceremony has its own lease. The resumable identity sweep bounds each
    // step so a large fleet can finish the sweep across multiple requests.
    let budget_each_exchange = matches!(
        command,
        Command::Onboard { .. }
            | Command::IdentityApply {
                session_key: None,
                all: true,
                ..
            }
    );
    run_with(
        command,
        move || {
            if session_identity {
                let cwd = std::env::current_dir().map_err(|error| error.to_string())?;
                if let Some(endpoint) = explicit_endpoint_with(env_setting)? {
                    Ok(endpoint)
                } else {
                    discover_session_from(&cwd)?.ok_or_else(|| identity_required(&cwd))
                }
            } else {
                discover()
            }
        },
        move |endpoint, request, deadline| {
            let started = if budget_each_exchange {
                Instant::now()
            } else {
                command_started
            };
            send_to_with_default_deadline(endpoint, request, deadline, started)
        },
        crate::harnesses::load_optional_from,
    )
}

fn run_with<D, S, H>(
    command: Command,
    discover_endpoint: D,
    send_request: S,
    load_harnesses: H,
) -> Result<(), String>
where
    D: FnOnce() -> Result<Endpoint, String>,
    S: Fn(&Endpoint, &RequestSpec, Option<Instant>) -> Result<Option<Value>, String>,
    H: Fn(&Endpoint, Instant) -> Result<Option<crate::harnesses::HarnessCatalog>, String>,
{
    let attempt_context = CommandContext::for_command(&command);
    match command {
        Command::Help | Command::CommandHelp(_) => {
            unreachable!("help is handled before dispatch")
        }
        Command::Accounts {
            action: action @ (AccountAction::List | AccountAction::Show(_)),
            identity,
            json,
        } => crate::accounts_cli::run_accounts(&discover_endpoint()?, &identity, &action, json),
        Command::Capacity {
            identity,
            action,
            json,
        } => crate::capacity_cli::run_capacity(&discover_endpoint()?, &identity, &action, json),
        Command::IdentityCurrent => print_current_session_identity(),
        Command::Doctor {
            identity,
            json,
            base_dir,
        } => crate::probe::run(json, base_dir, &identity),
        Command::AddUser {
            identity,
            user_id,
            admin,
        } => {
            // Resolve the requested org before inspecting or mutating local state. An
            // explicit remote endpoint must not get a user inserted into whichever
            // empty state.db happens to exist on this machine.
            let endpoint = discover_endpoint()?;
            let first_user = first_user_for_target(add_user_target_is_local(&endpoint), || {
                crate::users::create_first_if_local(&user_id, admin)
            })?;
            match first_user {
                crate::users::FirstUser::Created {
                    user_id,
                    is_admin,
                    created_at,
                } => {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({
                            "user": {
                                "userId": user_id,
                                "isAdmin": is_admin,
                                "createdAt": created_at
                            }
                        }))
                        .expect("JSON value serializes")
                    );
                    Ok(())
                }
                crate::users::FirstUser::Dispatch => {
                    require_session_endpoint(&identity, &endpoint)?;
                    let request = request(
                        &identity,
                        "add-user",
                        vec![],
                        vec![
                            string_field("userId", &user_id),
                            format!("\"isAdmin\":{admin}"),
                        ],
                    )
                    .with_attempt_context(attempt_context);
                    if let Some(result) = send_request(&endpoint, &request, None)? {
                        println!(
                            "{}",
                            serde_json::to_string_pretty(&result).expect("JSON value serializes")
                        );
                    }
                    Ok(())
                }
            }
        }
        Command::UpdateClients { identity } => crate::ceremonies::update_clients(&identity),
        Command::Assimilate(args) => crate::ceremonies::assimilate(args),
        Command::SessionConnect { .. } | Command::DecisionWatch { .. } => {
            unreachable!("session-connect is routed before the shared dispatcher")
        }
        Command::GithubAuthCheck { text_template } => {
            crate::github_auth::check_tool_call_stdin(text_template.as_deref())
        }
        Command::Onboard {
            identity,
            owner_user_id,
            provider,
            api_key,
            daemon_credential,
            endpoint: local_endpoint,
            provider_name: local_provider_name,
            hostname,
            remote,
            account,
            label,
        } => {
            if provider == "github" {
                return crate::github_auth::onboard(
                    hostname.as_deref().unwrap_or("github.com"),
                    remote.as_deref(),
                );
            }
            let endpoint = discover_endpoint()?;
            require_session_endpoint(&identity, &endpoint)?;
            let selected_account = std::cell::RefCell::new(account.clone());
            crate::ceremonies::onboard(
                &identity,
                &provider,
                api_key,
                daemon_credential,
                local_endpoint.as_deref(),
                local_provider_name.as_deref(),
                &endpoint,
                |endpoint, request, deadline| {
                    let mut request = request.clone();
                    if owner_user_id.is_none() && account.is_none() {
                        return send_request(endpoint, &request, deadline);
                    }

                    let mut body: serde_json::Value = serde_json::from_str(&request.body_json)
                        .expect("onboarding requests contain JSON");
                    if body["verb"] != "onboard" {
                        return send_request(endpoint, &request, deadline);
                    }
                    let begin = body["params"]["phase"] == "begin";
                    if let Some(owner) = &owner_user_id {
                        body["params"]["ownerUserId"] = owner.clone().into();
                    }
                    if let Some(id) = selected_account.borrow().as_ref() {
                        body["params"]["account"] = id.clone().into();
                    }
                    if begin {
                        if let Some(label) = &label {
                            body["params"]["label"] = label.clone().into();
                        }
                    }
                    request.body_json = body.to_string();
                    let result = send_request(endpoint, &request, deadline)?;
                    if begin && account.is_some() {
                        let id = result
                            .as_ref()
                            .and_then(|value| value["accountId"].as_str())
                            .filter(|id| id.starts_with("acct_"))
                            .ok_or("gateway did not bind the sign-in lease to an account")?;
                        if account
                            .as_deref()
                            .is_some_and(|selector| selector != "new" && selector != id)
                        {
                            return Err(
                                "gateway returned a different account for sign-in".to_owned()
                            );
                        }
                        selected_account.replace(Some(id.to_owned()));
                    }
                    Ok(result)
                },
                load_harnesses,
            )
        }
        Command::IdentityApply {
            identity,
            session_key: None,
            all: true,
        } => {
            let endpoint = discover_endpoint()?;
            require_session_endpoint(&identity, &endpoint)?;
            crate::identity_apply::run_all(
                |cursor| {
                    let request = build_identity_apply_step_request(&identity, cursor)
                        .with_attempt_context(attempt_context.clone());
                    send_request(&endpoint, &request, None)
                },
                &mut std::io::stdout().lock(),
                &mut std::io::stderr().lock(),
            )
        }
        command => {
            let endpoint = discover_endpoint()?;
            if let Some(reason) = local_harklight_identity_refusal(&command, &endpoint) {
                return Err(reason.to_owned());
            }
            if let Some(identity) = command_identity(&command) {
                require_session_endpoint(identity, &endpoint)?;
            }
            if matches!(command, Command::SettleTurn { .. }) {
                let version = RequestSpec {
                    attempt_context,
                    receipt_base_override: None,
                    path: "/version",
                    body_json: String::new(),
                };
                let advertised = send_request(&endpoint, &version, None)?;
                let present = advertised
                    .as_ref()
                    .and_then(|value| value.get("features"))
                    .and_then(Value::as_array)
                    .is_some_and(|features| {
                        features
                            .iter()
                            .any(|feature| feature.as_str() == Some("stale-turn-settlement-v1"))
                    });
                if !present {
                    return Err("capability_missing: stale-turn-settlement-v1".to_owned());
                }
            }
            if let Command::Transcript {
                roles,
                no_notices,
                since,
                ..
            } = &command
            {
                if !roles.is_empty() || *no_notices || since.is_some() {
                    let version = RequestSpec {
                        attempt_context,
                        receipt_base_override: None,
                        path: "/version",
                        body_json: String::new(),
                    };
                    let advertised = send_request(&endpoint, &version, None)?;
                    if !advertised
                        .as_ref()
                        .and_then(|v| v.get("features"))
                        .and_then(Value::as_array)
                        .is_some_and(|features| {
                            features
                                .iter()
                                .any(|f| f.as_str() == Some("transcript-filters-v1"))
                        })
                    {
                        return Err("capability_missing: transcript-filters-v1; upgrade the gateway to use transcript filters".to_owned());
                    }
                }
            }
            let request = build_request(&command)?;
            let mut command_failure = None;
            if let Some(result) = send_request(&endpoint, &request, None)? {
                if matches!(command, Command::Wake { .. })
                    || matches!(&command, Command::ConfigSet { setting, .. } if setting == "account-switching")
                {
                    if let Some(warnings) = result.get("warnings").and_then(Value::as_array) {
                        for warning in warnings {
                            if let Some(message) = warning.get("message").and_then(Value::as_str) {
                                eprintln!("{message}");
                            }
                        }
                    }
                }
                if matches!(command, Command::HarklightRetry { .. })
                    && result
                        .pointer("/counts/failed")
                        .and_then(Value::as_u64)
                        .is_some_and(|failed| failed > 0)
                {
                    command_failure =
                        Some("harklight-retry: one or more selected handles remain unavailable");
                }
                if matches!(command, Command::Transcript { text: true, .. }) {
                    print!(
                        "{}",
                        crate::transcript::render_text_with_cursor(
                            &result,
                            match &command {
                                Command::Transcript { before, after, .. } =>
                                    before.as_deref().or(after.as_deref()),
                                _ => None,
                            }
                        )?
                    );
                } else {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&result).expect("JSON value serializes")
                    );
                }
            }
            match command_failure {
                Some(message) => Err(message.to_owned()),
                None => Ok(()),
            }
        }
    }
}

fn add_user_target_is_local(endpoint: &Endpoint) -> bool {
    add_user_endpoint_matches_local(endpoint, &provisioned())
}

fn requires_session_discovery(command: &Command) -> bool {
    if matches!(command, Command::Capacity { .. }) {
        return false;
    }
    if matches!(command, Command::ToolCallObserved) {
        return true;
    }

    // The no-selector first-user bootstrap is local only. `run_with` still
    // requires a provisioned endpoint before it can create the first user, and
    // refuses a named remote endpoint without an explicit session credential.
    if matches!(
        command,
        Command::AddUser {
            identity: Identity::Session,
            ..
        }
    ) {
        return false;
    }

    command_identity(command).is_some_and(|identity| matches!(identity, Identity::Session))
}

fn first_user_for_target<F>(local: bool, create: F) -> Result<crate::users::FirstUser, String>
where
    F: FnOnce() -> Result<crate::users::FirstUser, String>,
{
    if local {
        create()
    } else {
        Ok(crate::users::FirstUser::Dispatch)
    }
}

/// The one case that may create a user without asking a gateway: this machine IS the
/// gateway host, and the request resolved to it because nothing else was named.
///
/// Both halves are provenance, not comparison. `Origin::Named` and `Origin::Session` each
/// say an endpoint was chosen deliberately, and a deliberate choice is honoured as made
/// even when it resolves to the same address and the same token as the local gateway --
/// which is precisely the case that used to fall through to a local mutation.
fn add_user_endpoint_matches_local(endpoint: &Endpoint, provisioned: &Provisioned) -> bool {
    matches!(provisioned, Provisioned::GatewayHost)
        && matches!(endpoint.origin, Origin::Provisioned)
}

fn require_session_endpoint(identity: &Identity, endpoint: &Endpoint) -> Result<(), String> {
    if matches!(identity, Identity::Session) && endpoint.session_file().is_none() {
        let cwd = std::env::current_dir().map_err(|error| error.to_string())?;
        return Err(identity_required(&cwd));
    }
    Ok(())
}

fn identity_required(cwd: &Path) -> String {
    format!(
        "identity required: no explicit --as, --as-user, or --as-process flag was passed, and no .tightbeam-session was found walking up from '{}' to the filesystem root. Run from a Tightbeam session, or select --as <role>, --as-user <userId>, or --as-process <name> with an organization credential. This is WHO the call is from, not the target. Run 'tightbeam help'.",
        cwd.display()
    )
}

fn local_harklight_identity_refusal(
    command: &Command,
    endpoint: &Endpoint,
) -> Option<&'static str> {
    // Session files carry session credentials, and explicitly named endpoints may carry
    // either a session or organization credential. Discovery cannot tell which kind of
    // token a Named endpoint holds, so preserve the local refusal there. Provisioned
    // gateway.json files are written with the organization credential and can use the
    // Gateway's existing durable denial.
    if !matches!(&endpoint.origin, Origin::Session(_) | Origin::Named) {
        return None;
    }

    match command {
        Command::HarklightSend { identity, .. }
            if matches!(identity, Identity::User(_) | Identity::Process(_)) =>
        {
            Some("harklight-send requires the authenticated session or one of its roles")
        }
        Command::HarklightBriefingsCatchup { identity, .. }
            if matches!(identity, Identity::User(_) | Identity::Process(_)) =>
        {
            Some("harklight-briefings-catchup requires an active admin-owned session")
        }
        Command::HarklightProgress { identity, .. }
        | Command::HarklightRevise { identity, .. }
        | Command::HarklightRetract { identity, .. }
        | Command::HarklightSettle { identity, .. }
        | Command::HarklightListenerRestore { identity, .. }
        | Command::HarklightRead { identity, .. }
        | Command::HarklightAck { identity, .. }
        | Command::HarklightReply { identity, .. }
        | Command::HarklightResult { identity, .. }
        | Command::HarklightFollow { identity, .. }
            if matches!(identity, Identity::User(_) | Identity::Process(_)) =>
        {
            Some("invalid Harklight command flags")
        }
        _ => None,
    }
}

fn command_identity(command: &Command) -> Option<&Identity> {
    match command {
        Command::PeopleMessage { .. } => Some(&Identity::Session),
        Command::Wake { identity, .. }
        | Command::Condition { identity, .. }
        | Command::FactGet { identity, .. }
        | Command::FactDemand { identity, .. }
        | Command::FactProducerClaim { identity, .. }
        | Command::FactProducers { identity }
        | Command::HarnessHealthObserveOther { identity, .. }
        | Command::HarnessHealthResolveOther { identity, .. }
        | Command::HarnessHealthReviewOther { identity, .. }
        | Command::HarnessHealthClosePromotion { identity, .. }
        | Command::HarnessHealthEvidenceOther { identity, .. }
        | Command::HarnessHealthRetry { identity, .. }
        | Command::ArtifactRecord { identity, .. }
        | Command::ArtifactContentTombstone { identity, .. }
        | Command::ArtifactContentFetch { identity, .. }
        | Command::ArtifactContentPromote { identity, .. }
        | Command::ArtifactContentCapacity { identity, .. }
        | Command::WorkspaceCleanup { identity, .. }
        | Command::Artifacts { identity, .. }
        | Command::HarklightSend { identity, .. }
        | Command::HarklightBriefingsCatchup { identity, .. }
        | Command::HarklightProgress { identity, .. }
        | Command::HarklightRevise { identity, .. }
        | Command::HarklightRetract { identity, .. }
        | Command::HarklightSettle { identity, .. }
        | Command::HarklightListenerRestore { identity, .. }
        | Command::HarklightRead { identity, .. }
        | Command::HarklightAck { identity, .. }
        | Command::HarklightReply { identity, .. }
        | Command::HarklightResult { identity, .. }
        | Command::HarklightFollow { identity, .. }
        | Command::HarklightRetry { identity, .. }
        | Command::Described { identity, .. }
        | Command::Spawn { identity, .. }
        | Command::List { identity }
        | Command::RoleBind { identity, .. }
        | Command::Retire { identity, .. }
        | Command::RetireWithdraw { identity, .. }
        | Command::Tune { identity, .. }
        | Command::SessionReparent { identity, .. }
        | Command::SessionCustodyTransfer { identity, .. }
        | Command::SessionPoSet { identity, .. }
        | Command::SessionRename { identity, .. }
        | Command::Capacity { identity, .. }
        | Command::SessionConnect { identity, .. }
        | Command::Assign { identity, .. }
        | Command::Dispatch { identity, .. }
        | Command::Ask { identity, .. }
        | Command::Answer { identity, .. }
        | Command::Return { identity, .. }
        | Command::OperatorAsk { identity, .. }
        | Command::SavedRuleSet { identity, .. }
        | Command::SavedRuleWithdraw { identity, .. }
        | Command::SavedRuleShow { identity, .. }
        | Command::OperatorRule { identity, .. }
        | Command::OperatorWithdraw { identity, .. }
        | Command::DecisionRequestsCatchup { identity, .. }
        | Command::DecisionRequests { identity, .. }
        | Command::DecisionRequest { identity, .. }
        | Command::AssignmentStopTurn { identity, .. }
        | Command::CancelTurn { identity, .. }
        | Command::RevokeAssignment { identity, .. }
        | Command::AssignmentOpenerAccept { identity, .. }
        | Command::ReopenAssignment { identity, .. }
        | Command::RepairAssignment { identity, .. }
        | Command::AssignmentCommitRefCorrect { identity, .. }
        | Command::WorkItemCreate { identity, .. }
        | Command::WorkItemHandoff { identity, .. }
        | Command::WorkItemUpdate { identity, .. }
        | Command::WorkItemGet { identity, .. }
        | Command::WorkItemWait { identity, .. }
        | Command::WorkItemWaitWithdraw { identity, .. }
        | Command::WorkItemTrace { identity, .. }
        | Command::Attend { identity, .. }
        | Command::Breathing { identity, .. }
        | Command::Transcript { identity, .. }
        | Command::Toplines { identity, .. }
        | Command::Topline { identity, .. }
        | Command::ToplineMutation { identity, .. }
        | Command::DurableToplines { identity, .. }
        | Command::DurableTopline { identity, .. }
        | Command::WorkItemIcebox { identity, .. }
        | Command::WorkItemReopen { identity, .. }
        | Command::WorkItemClose { identity, .. }
        | Command::WorkItemFail { identity, .. }
        | Command::Attest { identity, .. }
        | Command::MementoSet { identity, .. }
        | Command::Mementos { identity, .. }
        | Command::Attests { identity, .. }
        | Command::CheckAttest { identity, .. }
        | Command::AssignmentGet { identity, .. }
        | Command::Assignments { identity, .. }
        | Command::CancelWake { identity, .. }
        | Command::ResumeClaim { identity, .. }
        | Command::SettleTurn { identity, .. }
        | Command::IdentityEdit { identity, .. }
        | Command::SubtreeGuidanceSet { identity, .. }
        | Command::SubtreeGuidanceWithdraw { identity, .. }
        | Command::SubtreeGuidanceShow { identity, .. }
        | Command::IdentityStatus { identity, .. }
        | Command::IdentityRelearn { identity, .. }
        | Command::IdentityRepoint { identity, .. }
        | Command::Learn { identity, .. }
        | Command::Unlearn { identity, .. }
        | Command::KungfuList { identity }
        | Command::IdentityApply { identity, .. }
        | Command::Accounts { identity, .. }
        | Command::Onboard { identity, .. }
        | Command::AddUser { identity, .. }
        | Command::HolderProdReport { identity, .. }
        | Command::ConfigGet { identity, .. }
        | Command::ConfigSet { identity, .. }
        | Command::HostEnvSet { identity, .. }
        | Command::HostEnvList { identity, .. }
        | Command::HostEnvUnset { identity, .. }
        | Command::KungfuSetup { identity, .. }
        | Command::SentinelEnable { identity, .. }
        | Command::SentinelDisable { identity, .. }
        | Command::SentinelList { identity }
        | Command::SentinelEvents { identity }
        | Command::SentinelPost { identity, .. }
        | Command::SentinelDemand { identity, .. }
        | Command::SentinelSubscribe { identity, .. }
        | Command::SentinelSubscriptions { identity }
        | Command::SentinelUnsubscribe { identity, .. }
        | Command::SentinelEnvSet { identity, .. }
        | Command::SentinelEnvList { identity, .. }
        | Command::SentinelEnvUnset { identity, .. }
        | Command::HostToolchainSet { identity, .. }
        | Command::SessionDiagnose { identity, .. }
        | Command::HarnessProcessSettle { identity, .. }
        | Command::HarnessProcesses { identity } => Some(identity),
        Command::Help
        | Command::CommandHelp(_)
        | Command::IdentityCurrent
        | Command::Doctor { .. }
        | Command::ToolCallObserved
        | Command::GithubAuthCheck { .. }
        | Command::DecisionWatch { .. }
        | Command::UpdateClients { .. }
        | Command::Assimilate(_) => None,
    }
}

fn tune_model_params(
    setting: &str,
    harness: Option<&String>,
    model: Option<&String>,
    effort: &Option<String>,
    context: &Option<String>,
) -> Vec<String> {
    let mut params = vec![string_field("setting", setting)];
    if let Some(model) = model {
        params.push(string_field("model", model));
    }
    if let Some(harness) = harness {
        params.push(string_field("harness", harness));
    }
    if let Some(effort) = effort {
        params.push(string_field("effort", effort));
    }
    if let Some(context) = context {
        params.push(string_field("context", context));
    }
    params
}

fn print_current_session_identity() -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|error| error.to_string())?;
    let session_key = current_session_key_from(&cwd)?;
    println!(
        "{}",
        serde_json::to_string_pretty(&serde_json::json!({"sessionKey": session_key}))
            .expect("session identity serializes")
    );
    Ok(())
}

fn current_session_key_from(cwd: &Path) -> Result<String, String> {
    let root = std::env::var_os("TIGHTBEAM_SESSION_DISCOVERY_ROOT").map(PathBuf::from);
    for directory in cwd.ancestors() {
        if root
            .as_deref()
            .is_some_and(|root| !directory.starts_with(root))
        {
            break;
        }
        let path = directory.join(".tightbeam-session");
        match fs::symlink_metadata(&path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => {
                eprintln!(
                    "Session marker inspection failed ({:?}): {error}",
                    error.kind()
                );
                return Err(format!(
                    "session identity unavailable: cannot inspect marker '{}'",
                    path.display()
                ));
            }
            Ok(_) => {}
        }
        // An existing but unreadable/broken nearest marker must never fall back
        // to another session's ancestor. Errors omit both bytes and parser excerpts.
        let encoded = fs::read_to_string(&path).map_err(|error| {
            eprintln!("Session marker read failed ({:?}): {error}", error.kind());
            format!("malformed session marker '{}': unreadable", path.display())
        })?;
        let config: Value = serde_json::from_str(&encoded).map_err(|error| {
            eprintln!(
                "Session marker JSON decode failed ({:?}): invalid JSON at line {}, column {}",
                error.classify(),
                error.line(),
                error.column()
            );
            format!(
                "malformed session marker '{}': invalid JSON",
                path.display()
            )
        })?;
        return config
            .get("sessionKey")
            .and_then(Value::as_str)
            .filter(|key| !key.trim().is_empty())
            .map(str::to_owned)
            .ok_or_else(|| {
                format!(
                    "malformed session marker '{}': missing sessionKey",
                    path.display()
                )
            });
    }
    Err("session identity unavailable: no .tightbeam-session marker".to_owned())
}

#[cfg(test)]
mod tests {
    #[test]
    fn item_wait_commands_preserve_target_reason_and_fallback() {
        assert_eq!(
            body(&[
                "work-item-wait",
                "wi_1",
                "--decision",
                "dr_2",
                "--wait-reason",
                "Waiting for decision",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"work-item-wait","params":{"workItemId":"wi_1","waitReason":"Waiting for decision","decisionRequestId":"dr_2"}}"#
        );
        assert_eq!(
            body(&[
                "work-item-wait",
                "wi_1",
                "--when-fact",
                "dependency-ready",
                "--when-scope",
                "release-1",
                "--fallback-after",
                "3h",
                "--wait-reason",
                "Waiting for review",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"work-item-wait","params":{"workItemId":"wi_1","waitReason":"Waiting for review","afterMs":10800000,"conditionKind":"dependency-ready","conditionScope":"release-1"}}"#
        );
        assert_eq!(
            body(&["work-item-wait-withdraw", "wi_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"work-item-wait-withdraw","params":{"workItemId":"wi_1"}}"#
        );
    }

    #[test]
    fn parent_assignment_is_forwarded_for_both_opening_routes() {
        for args in [
            vec![
                "assign",
                "--subject",
                "child",
                "--session",
                "worker",
                "--parent-assignment",
                "parent-task",
            ],
            vec![
                "dispatch",
                "--subject",
                "child",
                "--to",
                "worker",
                "--brief",
                "do work",
                "--parent-assignment",
                "parent-task",
            ],
        ] {
            let encoded: serde_json::Value = serde_json::from_str(&body(&args)).unwrap();
            assert_eq!(encoded["params"]["parentAssignmentId"], "parent-task");
        }
    }

    #[test]
    fn harklight_lifecycle_wire_fields_and_order() {
        let commands = [
            (
                vec![
                    "harklight-send",
                    "--session",
                    "new",
                    "--sender-id",
                    "s",
                    "--title",
                    "t",
                    "--type",
                    "request",
                    "--reply",
                    "--kind",
                    "blocker",
                    "--importance",
                    "high",
                    "--stake",
                    "the demo slips",
                    "--by-when",
                    "2026-11-01T17:00:00Z",
                    "--supersedes",
                    "one",
                    "--supersedes",
                    "two",
                    "--supersedes",
                    "one",
                ],
                "harklight-send",
            ),
            (
                vec![
                    "harklight-revise",
                    "--message",
                    "m",
                    "--base-revision",
                    "2",
                    "--title",
                    "new",
                    "--clear-choices",
                ],
                "harklight-revise",
            ),
            (
                vec!["harklight-retract", "--message", "m"],
                "harklight-retract",
            ),
            (
                vec!["harklight-settle", "--message", "m"],
                "harklight-settle",
            ),
            (
                vec!["harklight-listener-restore", "--handle", "h"],
                "harklight-listener-restore",
            ),
            (
                vec!["harklight-follow", "--message", "m"],
                "harklight-follow",
            ),
            (
                vec!["harklight-follow", "--handle", "h"],
                "harklight-follow",
            ),
            (vec!["harklight-retry", "--all"], "harklight-retry"),
            (vec!["harklight-retry", "--message", "m"], "harklight-retry"),
            (vec!["harklight-retry", "--session", "h"], "harklight-retry"),
        ];
        for (args, verb) in commands {
            let command =
                crate::args::parse(args.into_iter().map(str::to_owned).collect()).unwrap();
            let request = build_request(&command).unwrap();
            let body: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
            assert_eq!(body["verb"], verb);
            if verb == "harklight-send" {
                assert_eq!(
                    body["params"]["supersedes"],
                    serde_json::json!(["one", "two", "one"])
                );
                assert_eq!(body["params"]["messageType"], "request");
                assert_eq!(body["params"]["messageKind"], "blocker");
                assert_eq!(body["params"]["importance"], "high");
                assert_eq!(body["params"]["stake"], "the demo slips");
                assert_eq!(body["params"]["byWhen"], "2026-11-01T17:00:00Z");
                assert_eq!(body["params"]["reply"], true);
            } else if verb == "harklight-follow" && body["params"].get("handle").is_some() {
                assert_eq!(body["params"]["handle"], "h");
            } else if verb == "harklight-listener-restore" {
                assert_eq!(body["params"]["handle"], "h");
            } else if verb == "harklight-retry" {
                if body["params"].get("all").is_some() {
                    assert_eq!(body["params"]["all"], true);
                } else if body["params"].get("messageId").is_some() {
                    assert_eq!(body["params"]["messageId"], "m");
                } else {
                    assert_eq!(body["params"]["handle"], "h");
                }
            } else {
                assert_eq!(body["params"]["messageId"], "m");
            }
            if verb == "harklight-revise" {
                assert_eq!(body["params"]["baseRevision"], 2);
                assert_eq!(body["params"]["clearChoices"], true);
            }
        }
    }

    #[test]
    fn harklight_agent_actions_wire_the_existing_server_inputs() {
        let commands: &[&[&str]] = &[
            &["harklight-read", "--handle", "h"],
            &["harklight-ack", "--handle", "h", "--event", "e"],
            &[
                "harklight-reply",
                "--handle",
                "h",
                "--request",
                "m",
                "--in-reply-to",
                "e",
                "--body",
                "answer",
                "--op-id",
                "op-1",
            ],
            &[
                "harklight-result",
                "--handle",
                "h",
                "--request",
                "m",
                "--in-reply-to",
                "e",
                "--status",
                "received",
            ],
        ];
        let verbs = [
            "harklight-read",
            "harklight-ack",
            "harklight-reply",
            "harklight-result",
        ];

        for (args, verb) in commands.iter().zip(verbs) {
            let command =
                crate::args::parse(args.iter().map(|value| (*value).to_owned()).collect()).unwrap();
            let request = build_request(&command).unwrap();
            let body: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
            assert_eq!(body["verb"], verb);
            assert_eq!(body["params"]["handle"], "h");
            match verb {
                "harklight-read" => {}
                "harklight-ack" => assert_eq!(body["params"]["eventId"], "e"),
                "harklight-reply" => {
                    assert_eq!(body["params"]["requestId"], "m");
                    assert_eq!(body["params"]["inReplyTo"], "e");
                    assert_eq!(body["params"]["body"], "answer");
                    assert_eq!(body["params"]["opId"], "op-1");
                }
                "harklight-result" => {
                    assert_eq!(body["params"]["requestId"], "m");
                    assert_eq!(body["params"]["inReplyTo"], "e");
                    assert_eq!(body["params"]["status"], "received");
                    assert!(body["params"].get("opId").is_none());
                }
                _ => unreachable!(),
            }
        }
    }

    #[test]
    fn account_switching_config_passes_selected_harness() {
        let parse =
            |args: &str| crate::args::parse(args.split_whitespace().map(str::to_owned).collect());

        for (args, expected) in [
            (
                "config get account-switching",
                serde_json::json!({"action": "get", "setting": "account-switching"}),
            ),
            (
                "config set account-switching on --harness claude",
                serde_json::json!({
                    "action": "set", "setting": "account-switching", "value": "on", "harness": "claude"
                }),
            ),
        ] {
            let request = build_request(&parse(args).unwrap()).unwrap();
            let body: Value = serde_json::from_str(&request.body_json).unwrap();
            assert_eq!(body["verb"], "config");
            assert_eq!(body["params"], expected);
        }

        assert!(parse("config set account-switching off --harness cursor").is_err());
        assert!(parse("config set account-switching maybe").is_err());
    }

    #[test]
    fn harklight_change_commands_send_session_and_op_id_when_given() {
        for (args, verb, key, value) in [
            (
                vec!["harklight-retract", "--message", "m", "--session", "h"],
                "harklight-retract",
                "handle",
                "h",
            ),
            (
                vec![
                    "harklight-revise",
                    "--message",
                    "m",
                    "--base-revision",
                    "2",
                    "--title",
                    "new",
                    "--session",
                    "h",
                ],
                "harklight-revise",
                "handle",
                "h",
            ),
            (
                vec!["harklight-settle", "--message", "m", "--op-id", "k"],
                "harklight-settle",
                "opId",
                "k",
            ),
        ] {
            let command =
                crate::args::parse(args.into_iter().map(str::to_owned).collect()).unwrap();
            let request = build_request(&command).unwrap();
            let body: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
            assert_eq!(body["verb"], verb);
            assert_eq!(body["params"]["messageId"], "m");
            assert_eq!(body["params"][key], value);
        }
    }

    #[test]
    fn builds_agent_decision_bodies() {
        assert_eq!(
            body(&[
                "ask",
                "--session",
                "agent:r",
                "--question",
                "Why?",
                "--about",
                "asg_1",
                "--as",
                "coder"
            ]),
            r#"{"as":"coder","verb":"ask","sessionKey":"agent:r","params":{"question":"Why?","assignmentId":"asg_1"}}"#
        );
        assert_eq!(
            body(&[
                "answer",
                "--request",
                "dr_1",
                "--answer",
                "Yes",
                "--as",
                "coder"
            ]),
            r#"{"as":"coder","verb":"answer","params":{"request":"dr_1","answer":"Yes"}}"#
        );
        assert_eq!(
            body(&[
                "return",
                "--request",
                "dr_1",
                "--reason",
                "Need proof",
                "--as",
                "coder"
            ]),
            r#"{"as":"coder","verb":"return","params":{"request":"dr_1","reason":"Need proof"}}"#
        );
    }

    #[test]
    fn identity_current_projects_nearest_key_and_refuses_wrong_session_fallback() {
        let root = std::env::temp_dir().join(format!(
            "identity-current-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let nested = root.join("nested");
        let cwd = nested.join("work");
        std::fs::create_dir_all(&cwd).unwrap();
        let marker = nested.join(".tightbeam-session");
        std::fs::write(
            root.join(".tightbeam-session"),
            r#"{"sessionKey":"ancestor","token":"ancestor-secret"}"#,
        )
        .unwrap();
        std::fs::write(
            &marker,
            r#"{"sessionKey":"nearest","token":"nearest-secret","url":"https://unused.invalid"}"#,
        )
        .unwrap();
        assert_eq!(super::current_session_key_from(&cwd).unwrap(), "nearest");
        for malformed in [
            r#"{"token":"private-value"}"#,
            r#"{"sessionKey":42}"#,
            r#"{"sessionKey":" "}"#,
            r#"{"sessionKey":"private-value", broken"#,
        ] {
            std::fs::write(&marker, malformed).unwrap();
            let error = super::current_session_key_from(&cwd).unwrap_err();
            assert!(error.starts_with("malformed session marker"));
            assert!(!error.contains("private-value"));
            assert!(!error.contains("ancestor-secret"));
        }
        #[cfg(unix)]
        {
            std::fs::remove_file(&marker).unwrap();
            std::os::unix::fs::symlink(nested.join("missing-target"), &marker).unwrap();
            assert!(
                super::current_session_key_from(&cwd)
                    .unwrap_err()
                    .contains("unreadable")
            );
            std::fs::remove_file(&marker).unwrap();
        }
        #[cfg(not(unix))]
        std::fs::remove_file(&marker).unwrap();
        std::fs::remove_file(root.join(".tightbeam-session")).unwrap();
        assert!(
            super::current_session_key_from(&cwd)
                .unwrap_err()
                .starts_with("session identity unavailable")
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    use super::*;

    #[test]
    fn model_refusal_keeps_harness_text_and_reported_options_in_human_output() {
        let fields = serde_json::json!({
            "code": "model_apply_failed",
            "message": "Invalid value for config option model: future-model",
            "offeredOptions": [
                {"value": "opus[1m]", "name": "Opus 5.5"},
                {"value": "sonnet", "name": "Sonnet"}
            ]
        });
        let human = refusal_sentence(400, fields.as_object().unwrap());
        assert!(human.starts_with("Invalid value for config option model: future-model\n"));
        assert!(human.contains("\"value\":\"opus[1m]\""));
        assert!(human.contains("\"value\":\"sonnet\""));
    }
    use crate::args;
    use std::collections::HashMap;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn parse(values: &[&str]) -> Command {
        args::parse(values.iter().map(|value| (*value).to_owned()).collect()).unwrap()
    }

    fn body(values: &[&str]) -> String {
        build_request(&parse(values)).unwrap().body_json
    }

    #[test]
    fn cli_dispatch_contract_parses_and_emits_each_wire_verb() {
        let cases: std::collections::BTreeMap<String, Option<Vec<String>>> = serde_json::from_str(
            include_str!("../../test/fixtures/cli_dispatch_contract.json"),
        )
        .unwrap();
        let catalog = crate::harnesses::catalog().unwrap();
        let mut failures = Vec::new();

        for (expected, argv) in cases {
            let result = match argv {
                Some(argv) => {
                    args::parse_with_catalog(argv, &catalog).and_then(|command| match command {
                        Command::Assimilate(_) => Ok(build_register_host_request(
                            &Identity::Session,
                            "fixture",
                            "fixture",
                            "/fixture",
                            "/fixture/cli",
                            "/fixture/adapters",
                        )),
                        Command::UpdateClients { identity } => {
                            Ok(build_update_clients_request(&identity))
                        }
                        _ => build_request(&command),
                    })
                }
                None => Err("missing CLI arguments".to_owned()),
            };

            match result {
                Ok(request) => match serde_json::from_str::<Value>(&request.body_json) {
                    Ok(body) if request.path == "/agent/dispatch" && body["verb"] == expected => {}
                    Ok(body) => failures.push(format!(
                        "{expected}: emitted {} with verb {}",
                        request.path, body["verb"]
                    )),
                    Err(error) => {
                        failures.push(format!("{expected}: invalid request JSON: {error}"))
                    }
                },
                Err(error) => failures.push(format!("{expected}: {error}")),
            }
        }

        assert!(failures.is_empty(), "{}", failures.join("\n"));
    }

    #[test]
    fn send_command_builds_one_request_without_caller_origin() {
        let request: Value = serde_json::from_str(&body(&[
            "harklight-send",
            "--session",
            "new",
            "--sender-id",
            "sender",
            "--title",
            "Question",
            "--type",
            "request",
            "--decision-request-id",
            "dr_12345678-1234-4234-8234-123456789abc",
            "--choices-json",
            r#"["Yes"]"#,
        ]))
        .unwrap();
        assert_eq!(request["verb"], "harklight-send");
        assert_eq!(request["params"]["harklightSession"], "new");
        assert_eq!(request["params"]["senderId"], "sender");
        assert_eq!(request["params"]["messageType"], "request");
        assert_eq!(request["params"]["reply"], false);
        assert_eq!(
            request["params"]["decisionRequestId"],
            "dr_12345678-1234-4234-8234-123456789abc"
        );
        assert_eq!(request["params"]["choices"], serde_json::json!(["Yes"]));
        assert!(request.get("sessionKey").is_none());
        assert!(request["params"].get("sessionKey").is_none());
        assert!(request["params"].get("account").is_none());
    }

    #[test]
    fn send_command_carries_a_named_account() {
        let request: Value = serde_json::from_str(&body(&[
            "harklight-send",
            "--session",
            "new",
            "--sender-id",
            "sender",
            "--title",
            "Update",
            "--type",
            "fyi",
            "--account",
            "hosted",
        ]))
        .unwrap();
        assert_eq!(request["verb"], "harklight-send");
        assert_eq!(request["params"]["account"], "hosted");
    }

    #[test]
    fn progress_send_keeps_type_kind_and_answer_controls() {
        let base = [
            "harklight-send",
            "--session",
            "new",
            "--sender-id",
            "sender",
            "--title",
            "Question",
            "--progress",
            "42",
            "--progress-stage",
            " Review ",
            "--type",
            "request",
            "--kind",
            "progress",
        ];
        let choices = [
            base.as_slice(),
            &["--choices-json", r#"["Proceed"]"#, "--reply"],
        ]
        .concat();
        let answer_ui = [base.as_slice(), &["--answer-ui", "cover.json"]].concat();

        for args in [&choices, &answer_ui] {
            let request: Value = serde_json::from_str(&body(args)).unwrap();
            assert_eq!(request["verb"], "harklight-send");
            let params = &request["params"];
            assert_eq!(params["messageType"], "request");
            assert_eq!(params["messageKind"], "progress");
            assert_eq!(params["progress"], 42);
            assert_eq!(params["progressStage"], " Review ");
            if args == &choices {
                assert_eq!(params["choices"], serde_json::json!(["Proceed"]));
                assert_eq!(params["reply"], true);
            } else {
                assert_eq!(params["answerUi"], "cover.json");
            }
        }
    }

    #[test]
    fn fyi_send_builds_seen_only_request_without_caller_origin() {
        let request: Value = serde_json::from_str(&body(&[
            "harklight-send",
            "--session",
            "new",
            "--sender-id",
            "sender",
            "--title",
            "Build finished",
            "--type",
            "fyi",
        ]))
        .unwrap();

        assert_eq!(request["verb"], "harklight-send");
        assert_eq!(request["params"]["messageType"], "fyi");
        assert_eq!(request["params"]["reply"], false);
        assert_eq!(request["params"]["choices"], serde_json::json!([]));
        assert!(request.get("sessionKey").is_none());
        assert!(request["params"].get("sessionKey").is_none());
        assert!(request["params"].get("informational").is_none());
    }

    #[test]
    fn catchup_limit_is_sent_as_a_number() {
        let request: Value =
            serde_json::from_str(&body(&["harklight-briefings-catchup", "--limit", "3"])).unwrap();

        assert_eq!(request["verb"], "harklight-briefings-catchup");
        assert_eq!(request["params"]["limit"], 3);
    }

    #[test]
    fn harklight_send_keeps_answer_ui_path_as_an_unchanged_scalar() {
        let request: Value = serde_json::from_str(&body(&[
            "harklight-send",
            "--session",
            "new",
            "--sender-id",
            "sender",
            "--title",
            "Choose a cover",
            "--type",
            "request",
            "--answer-ui",
            "/tmp/cover assets/answer-ui.json",
            "--files-json",
            r#"["/tmp/cover-a.jpg","/tmp/cover-b.jpg"]"#,
        ]))
        .unwrap();

        assert_eq!(request["verb"], "harklight-send");
        assert_eq!(
            request["params"]["answerUi"],
            "/tmp/cover assets/answer-ui.json"
        );
        assert_eq!(
            request["params"]["files"],
            serde_json::json!(["/tmp/cover-a.jpg", "/tmp/cover-b.jpg"])
        );
    }

    #[test]
    fn documented_work_item_body_invocation_keeps_a_prefixed_identity() {
        let request: serde_json::Value = serde_json::from_str(&body(&[
            "--as",
            "coder",
            "work-item-update",
            "wi_1",
            "--body",
            "editable body",
        ]))
        .unwrap();

        assert_eq!(
            request,
            serde_json::json!({
                "as": "coder",
                "verb": "work-item-update",
                "params": {"workItemId": "wi_1", "body": "editable body"}
            })
        );
    }

    #[test]
    fn process_owned_creates_send_owner_as_data() {
        for argv in [
            vec!["work-item-create", "--title", "Task"],
            vec![
                "work-item-handoff",
                "--title",
                "Task",
                "--delivery-owner",
                "agent:holder",
                "--brief",
                "Deliver the task",
            ],
            vec![
                "topline-create",
                "--title",
                "Objective",
                "--key",
                "objective-create",
            ],
            vec!["spawn", "--display", "Worker", "--key", "worker-create"],
            vec!["onboard", "openai"],
            vec!["assign", "--session", "child", "--subject", "Task"],
            vec![
                "dispatch",
                "--to",
                "child",
                "--subject",
                "Task",
                "--brief",
                "Do work",
            ],
        ] {
            let mut argv = argv;
            argv.extend(["--owner", "carla", "--as-process", "automation"]);
            let request: serde_json::Value = serde_json::from_str(&body(&argv)).unwrap();
            assert_eq!(request["asProcess"], "automation");
            assert_eq!(request["params"]["ownerUserId"], "carla");
            assert!(request.get("asUser").is_none());
        }
    }

    #[test]
    fn harklight_focus_commands_send_their_verb_with_no_params_or_target() {
        for verb in ["harklight-focus", "harklight-focus-subscribe"] {
            let request = build_request(&parse(&[verb])).unwrap();
            assert_eq!(request.path, "/agent/dispatch");
            assert_eq!(
                serde_json::from_str::<serde_json::Value>(&request.body_json).unwrap(),
                serde_json::json!({"verb": verb, "params": {}})
            );
        }
    }

    #[test]
    fn tombstone_sends_sha_reason_and_identity() {
        let request = build_request(&parse(&[
            "artifact-content-tombstone",
            "hash",
            "--reason",
            "unused",
            "--as-user",
            "carla",
        ]))
        .unwrap();
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&request.body_json).unwrap(),
            serde_json::json!({"verb":"artifact-content-tombstone", "asUser":"carla", "params":{"sha256":"hash", "reason":"unused"}})
        );
    }

    #[test]
    fn artifact_content_fetch_sends_only_id_and_authenticated_identity() {
        let request = build_request(&parse(&[
            "artifact-content-fetch",
            "art_fixture",
            "--as-user",
            "carla",
        ]))
        .unwrap();
        assert_eq!(request.path, "/agent/dispatch");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&request.body_json).unwrap(),
            serde_json::json!({
                "verb": "artifact-content-fetch",
                "asUser": "carla",
                "params": {"artifactId": "art_fixture"}
            })
        );
    }

    #[test]
    fn workspace_cleanup_commands_send_action_and_optional_session_scope() {
        let status = build_request(&parse(&[
            "workspace-cleanup",
            "status",
            "--as-user",
            "owner",
        ]))
        .unwrap();
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&status.body_json).unwrap(),
            serde_json::json!({
                "verb": "workspace-cleanup",
                "asUser": "owner",
                "params": {"action": "status"}
            })
        );

        let retry = build_request(&parse(&[
            "workspace-cleanup",
            "retry",
            "--session",
            "retired-key",
        ]))
        .unwrap();
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&retry.body_json).unwrap(),
            serde_json::json!({
                "verb": "workspace-cleanup",
                "params": {"action": "retry", "sessionKey": "retired-key"}
            })
        );
    }

    #[test]
    fn session_reparent_preserves_opaque_keys_and_requires_explicit_retry_key() {
        assert_eq!(
            body(&[
                "session-reparent",
                "--session",
                "child with space",
                "--parent",
                "parent",
                "--assignment",
                "asg_one",
                "--key",
                "correction",
                "--as-user",
                "owner"
            ]),
            r#"{"asUser":"owner","verb":"session-reparent","params":{"sessionKey":"child with space","parentSessionKey":"parent","assignmentId":"asg_one","idempotencyKey":"correction"}}"#
        );
        assert_eq!(
            body(&[
                "session-reparent",
                "--session",
                "empty child",
                "--parent",
                "parent",
                "--key",
                "topology",
                "--as-user",
                "owner",
            ]),
            r#"{"asUser":"owner","verb":"session-reparent","params":{"sessionKey":"empty child","parentSessionKey":"parent","idempotencyKey":"topology"}}"#
        );

        for missing in ["--session", "--parent", "--key"] {
            let mut args = vec!["session-reparent"];
            for (flag, value) in [
                ("--session", "child"),
                ("--parent", "parent"),
                ("--assignment", "asg_one"),
                ("--key", "correction"),
            ] {
                if flag != missing {
                    args.extend([flag, value]);
                }
            }
            assert!(crate::args::parse(args.iter().map(|v| (*v).to_owned()).collect()).is_err());
        }
    }

    #[test]
    fn session_custody_transfer_requires_exact_endpoints_and_retry_key() {
        assert_eq!(
            body(&[
                "session-custody-transfer",
                "--from",
                "old seat",
                "--to",
                "new seat",
                "--key",
                "move-one",
                "--as-user",
                "owner",
            ]),
            r#"{"asUser":"owner","verb":"session-custody-transfer","params":{"fromSessionKey":"old seat","toSessionKey":"new seat","idempotencyKey":"move-one"}}"#
        );

        assert_eq!(
            body(&[
                "session-custody-transfer",
                "--from",
                "old seat",
                "--to",
                "new seat",
                "--parent",
                "new parent",
                "--key",
                "move-two",
                "--as-user",
                "owner",
            ]),
            r#"{"asUser":"owner","verb":"session-custody-transfer","params":{"fromSessionKey":"old seat","toSessionKey":"new seat","parentSessionKey":"new parent","idempotencyKey":"move-two"}}"#
        );

        for missing in ["--from", "--to", "--key"] {
            let mut args = vec!["session-custody-transfer"];
            for (flag, value) in [("--from", "old"), ("--to", "new"), ("--key", "move-one")] {
                if flag != missing {
                    args.extend([flag, value]);
                }
            }
            assert!(crate::args::parse(args.iter().map(|v| (*v).to_owned()).collect()).is_err());
        }
    }

    #[test]
    fn assignment_opener_accept_names_one_assignment_and_optional_successor() {
        assert_eq!(
            body(&["assignment-opener-accept", "asg_one", "--as-user", "owner"]),
            r#"{"asUser":"owner","verb":"assignment-opener-accept","params":{"assignmentId":"asg_one"}}"#
        );
        assert_eq!(
            body(&[
                "assignment-opener-accept",
                "asg_one",
                "--to",
                "new seat",
                "--as-user",
                "owner",
            ]),
            r#"{"asUser":"owner","verb":"assignment-opener-accept","params":{"assignmentId":"asg_one","toSessionKey":"new seat"}}"#
        );
        for args in [
            vec!["assignment-opener-accept"],
            vec!["assignment-opener-accept", "asg_one", "asg_two"],
            vec![
                "assignment-opener-accept",
                "asg_one",
                "--to",
                "a",
                "--to",
                "b",
            ],
        ] {
            assert!(crate::args::parse(args.iter().map(|v| (*v).to_owned()).collect()).is_err());
        }
    }

    #[test]
    fn session_po_set_preserves_exact_role_and_requires_explicit_retry_key() {
        assert_eq!(
            body(&[
                "session-po-set",
                "--session",
                "orchestrator with space",
                "--po-role",
                "product-owner:news",
                "--key",
                "association-one",
                "--as",
                "orchestrator:delivery"
            ]),
            r#"{"as":"orchestrator:delivery","verb":"session-po-set","params":{"sessionKey":"orchestrator with space","poRole":"product-owner:news","idempotencyKey":"association-one"}}"#
        );

        for missing in ["--session", "--po-role", "--key"] {
            let mut args = vec!["session-po-set"];
            for (flag, value) in [
                ("--session", "orchestrator"),
                ("--po-role", "product-owner:news"),
                ("--key", "association-one"),
            ] {
                if flag != missing {
                    args.extend([flag, value]);
                }
            }
            assert!(crate::args::parse(args.iter().map(|v| (*v).to_owned()).collect()).is_err());
        }
    }

    #[test]
    fn session_rename_sends_the_display_name_on_the_stable_session_target() {
        assert_eq!(
            body(&[
                "session-rename",
                "--session",
                "session key with spaces",
                "--display-name",
                "  ATC PO  ",
                "--as-user",
                "rename-owner"
            ]),
            r#"{"asUser":"rename-owner","verb":"tune","sessionKey":"session key with spaces","params":{"setting":"rename","displayName":"  ATC PO  "}}"#
        );

        // The CLI preserves an explicit empty value for the server's shared
        // parameter-specific validation instead of treating it as a missing flag.
        assert_eq!(
            body(&[
                "session-rename",
                "--session",
                "session-key",
                "--display-name",
                ""
            ]),
            r#"{"verb":"tune","sessionKey":"session-key","params":{"setting":"rename","displayName":""}}"#
        );

        for missing in ["--session", "--display-name"] {
            let mut args = vec!["session-rename"];
            for (flag, value) in [("--session", "session-key"), ("--display-name", "New Name")] {
                if flag != missing {
                    args.extend([flag, value]);
                }
            }
            assert!(
                crate::args::parse(args.iter().map(|value| (*value).to_owned()).collect()).is_err()
            );
        }
    }

    #[test]
    fn resume_claim_builds_an_exact_head_request() {
        assert_eq!(
            body(&[
                "resume-claim",
                "--session",
                "held-session",
                "--seq",
                "42",
                "--as-user",
                "test-caller"
            ]),
            r#"{"asUser":"test-caller","verb":"resume-claim","params":{"sessionKey":"held-session","turnSeq":42}}"#
        );
    }

    #[test]
    fn builds_exact_launch_settlement_request() {
        assert_eq!(
            body(&[
                "harness-process",
                "settle",
                "launch-one",
                "--adapter-key",
                "claude:shared@worker",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"harness-process-settle","params":{"launchId":"launch-one","adapterKey":"claude:shared@worker"}}"#
        );
    }

    #[test]
    fn holder_prod_report_dispatches_a_read_with_exact_window() {
        let command = parse(&["holder-prod-report", "--since", "1000", "--until", "2000"]);
        let request = build_request(&command).unwrap();
        let body: Value = serde_json::from_str(&request.body_json).unwrap();
        assert_eq!(body["verb"], "holder-prod-report");
        assert_eq!(
            body["params"],
            serde_json::json!({"since": 1000, "until": 2000})
        );
    }

    #[test]
    fn builds_harness_process_list_request() {
        assert_eq!(
            body(&["harness-process", "list", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"harness-processes","params":{}}"#
        );
    }

    #[test]
    fn tune_refusals_remain_machine_readable_json() {
        assert_eq!(
            tune_refusal_json(
                409,
                r#"{"error":{"code":"same_harness","message":"omit --harness"}}"#
            ),
            r#"{"code":"same_harness","httpStatus":409,"message":"omit --harness","ok":false}"#
        );
    }

    #[test]
    fn an_undecodable_tune_refusal_stays_one_json_object() {
        let refusal: Value = serde_json::from_str(&tune_refusal_json(
            502,
            "upstream sk-fixture-SENTINEL-0123456789abcdef",
        ))
        .unwrap();
        assert_eq!(refusal["ok"], false);
        assert_eq!(refusal["httpStatus"], 502);
        assert_eq!(refusal["code"], "response_undecodable");
        assert_eq!(refusal["body"], "upstream [REDACTED:token]");

        let refusal: Value = serde_json::from_str(&tune_refusal_json(500, r#""down""#)).unwrap();
        assert_eq!(
            refusal,
            serde_json::json!({"ok": false, "httpStatus": 500, "body": "down"})
        );
    }

    #[test]
    fn tune_refusals_preserve_verified_runtime_and_cleanup_fields() {
        let refusal = tune_refusal_json(
            409,
            r#"{"error":{"code":"runtime_config_mismatch","message":"readback differed","model":"gpt-5.6-sol","effort":"high","projectionCommitted":false,"cleanupStatus":"unverified","lifecycleEventId":"le_123","warnings":["candidate close unverified"]}}"#,
        );

        assert_eq!(
            serde_json::from_str::<Value>(&refusal).unwrap(),
            serde_json::json!({
                "ok": false,
                "httpStatus": 409,
                "code": "runtime_config_mismatch",
                "message": "readback differed",
                "model": "gpt-5.6-sol",
                "effort": "high",
                "projectionCommitted": false,
                "cleanupStatus": "unverified",
                "lifecycleEventId": "le_123",
                "warnings": ["candidate close unverified"]
            })
        );
    }

    #[test]
    fn add_user_builds_the_ordinary_authenticated_gateway_request() {
        assert_eq!(
            body(&["add-user", "guest", "--admin", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"add-user","params":{"userId":"guest","isAdmin":true}}"#
        );
    }

    #[test]
    fn no_selector_add_user_can_resolve_the_local_first_user_bootstrap() {
        let bootstrap = parse(&["add-user", "smoke-admin", "--admin"]);
        assert!(!requires_session_discovery(&bootstrap));

        let ordinary_session_call = parse(&["work-item-get", "wi_1"]);
        assert!(requires_session_discovery(&ordinary_session_call));

        let retry_call = parse(&["harklight-retry", "--all"]);
        assert!(requires_session_discovery(&retry_call));

        let explicit_user = parse(&["add-user", "guest", "--as-user", "carla"]);
        assert!(!requires_session_discovery(&explicit_user));
    }

    #[test]
    fn harklight_retry_preserves_existing_authenticated_identities() {
        let endpoint = Endpoint {
            base: "http://gateway.example:11373".to_owned(),
            token: "fixture-token".to_owned(),
            origin: Origin::Session(PathBuf::from("/work/.tightbeam-session")),
        };

        for identity in [
            Identity::User("owner".to_owned()),
            Identity::Process("worker".to_owned()),
        ] {
            let command = Command::HarklightRetry {
                identity,
                all: true,
                message: None,
                handle: None,
            };

            assert_eq!(local_harklight_identity_refusal(&command, &endpoint), None);
        }
    }

    /// The case the value comparison could not see.
    ///
    /// `--url` naming a remote gateway that happens to share the local token -- one org's
    /// token deployed on two hosts, or a satellite pointed back at its own gateway -- was
    /// classified LOCAL and inserted a user into whatever `state.db` this machine had.
    /// The comparison that shipped could not distinguish it because there is nothing in
    /// the values to distinguish; the fixtures below share base AND token deliberately,
    /// so nothing here can pass by comparing them.
    #[test]
    fn an_explicit_remote_add_user_target_cannot_use_the_local_empty_org_exception() {
        let base = "http://127.0.0.1:11373".to_owned();
        let token = "tbc_local".to_owned();
        let provisioned = Endpoint {
            base: base.clone(),
            token: token.clone(),
            origin: Origin::Provisioned,
        };
        let named = Endpoint {
            base: base.clone(),
            token: token.clone(),
            origin: Origin::Named,
        };
        let session = Endpoint {
            base,
            token,
            origin: Origin::Session(PathBuf::from("/work/.tightbeam-session")),
        };

        assert!(add_user_endpoint_matches_local(
            &provisioned,
            &Provisioned::GatewayHost
        ));
        assert!(
            !add_user_endpoint_matches_local(&named, &Provisioned::GatewayHost),
            "an endpoint named on the command line is the operator's choice of target, \
             whatever it resolves to"
        );
        assert!(!add_user_endpoint_matches_local(
            &session,
            &Provisioned::GatewayHost
        ));
        assert!(!add_user_endpoint_matches_local(
            &provisioned,
            &Provisioned::Satellite {
                machine: Some("worker".to_owned())
            }
        ));
        assert_eq!(
            first_user_for_target(false, || panic!("remote target attempted local mutation")),
            Ok(crate::users::FirstUser::Dispatch)
        );
    }

    #[test]
    fn transcript_filters_probe_capability_and_preserve_request_filters() {
        use std::cell::RefCell;
        for supported in [false, true] {
            let paths = RefCell::new(Vec::new());
            let command = parse(&[
                "transcript",
                "--session",
                "session-key",
                "--role",
                "user",
                "--role",
                "assistant",
                "--no-notices",
                "--since",
                "2h",
                "--limit",
                "2",
                "--as",
                "fixture",
            ]);
            let result = run_with(
                command,
                || {
                    Ok(Endpoint {
                        base: "http://gateway.test".to_owned(),
                        token: "fixture".to_owned(),
                        origin: Origin::Provisioned,
                    })
                },
                |_, request, _| {
                    paths.borrow_mut().push(request.path);
                    if request.path == "/version" {
                        return Ok(Some(
                            serde_json::json!({"features": if supported { vec!["transcript-filters-v1"] } else { vec![] }}),
                        ));
                    }
                    let body: Value = serde_json::from_str(&request.body_json).unwrap();
                    assert_eq!(
                        body["params"],
                        serde_json::json!({"sessionKey": "session-key", "roles": ["user", "assistant"], "noNotices": true, "since": "2h", "limit": 2})
                    );
                    Ok(None)
                },
                |_, _| panic!("unexpected harness lookup"),
            );
            if supported {
                assert!(result.is_ok());
                assert_eq!(*paths.borrow(), vec!["/version", "/agent/dispatch"]);
            } else {
                assert!(
                    result
                        .unwrap_err()
                        .contains("capability_missing: transcript-filters-v1")
                );
                assert_eq!(*paths.borrow(), vec!["/version"]);
            }
        }
    }

    #[test]
    fn settlement_capability_probe_uses_get_on_the_http_wire() {
        use std::io::{BufRead, BufReader, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut lines = Vec::new();
            loop {
                let mut line = String::new();
                assert!(reader.read_line(&mut line).unwrap() > 0);
                if line == "\r\n" {
                    break;
                }
                lines.push(line);
            }
            let body = r#"{"features":["stale-turn-settlement-v1"]}"#;
            write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
            lines
        });
        let endpoint = Endpoint {
            base: format!("http://{address}"),
            token: "fixture-token".to_owned(),
            origin: Origin::Provisioned,
        };
        let result = send_to_with_timeout(
            &endpoint,
            &RequestSpec {
                attempt_context: None,
                receipt_base_override: None,
                path: "/version",
                body_json: String::new(),
            },
            Some(Duration::from_secs(5)),
        )
        .unwrap()
        .unwrap();
        assert_eq!(result["features"][0], "stale-turn-settlement-v1");
        let lines = server.join().unwrap();
        assert_eq!(lines[0], "GET /version HTTP/1.1\r\n");
        assert!(
            lines
                .iter()
                .any(|line| line.to_ascii_lowercase() == "authorization: bearer fixture-token\r\n")
        );
    }

    #[test]
    fn gateway_request_owns_authentication_and_cli_version_for_every_path() {
        let endpoint = Endpoint {
            base: "http://gateway.example:11373".to_owned(),
            token: "tbc_org".to_owned(),
            origin: Origin::Provisioned,
        };

        for (method, path, terminal_protocol) in [
            ("POST", "/agent/dispatch", false),
            ("POST", "/agent/tool-call-observed", false),
            ("POST", "/agent/terminal", true),
            ("GET", "/harnesses", false),
        ] {
            let request = gateway_request(method, &endpoint, path, None);
            assert_eq!(request.method(), method);
            assert_eq!(request.url(), format!("http://gateway.example:11373{path}"));
            assert_eq!(request.header("authorization"), Some("Bearer tbc_org"));
            assert_eq!(
                request.header("x-tightbeam-cli-version"),
                Some(env!("CARGO_PKG_VERSION"))
            );
            assert_eq!(
                request.header("x-tightbeam-terminal-version"),
                terminal_protocol.then_some("1")
            );
        }
    }

    #[test]
    fn surrender_no_longer_uses_the_terminal_protocol() {
        let request = build_request(&parse(&[
            "attest",
            "asg_1",
            "--kind",
            "surrender",
            "--note",
            "incompatible client",
        ]))
        .unwrap();
        assert_eq!(request.path, "/agent/dispatch");
        assert_eq!(
            request.body_json,
            r#"{"verb":"attest","params":{"assignmentId":"asg_1","kind":"surrender","note":"incompatible client"}}"#
        );
    }

    #[test]
    fn cron_wake_preserves_assignment_link_and_rejects_other_triggers() {
        assert_eq!(
            body(&[
                "wake",
                "--session",
                "recipient",
                "--prompt",
                "check",
                "--cron",
                "*/30 * * * *",
                "--class",
                "status-query"
            ]),
            r#"{"verb":"wake","sessionKey":"recipient","params":{"prompt":"check","cron":"*/30 * * * *","class":"status-query"}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--session",
                "recipient",
                "--prompt",
                "check",
                "--cron",
                "*/30 * * * *",
                "--assignment",
                "asg_recurring"
            ]),
            r#"{"verb":"wake","sessionKey":"recipient","params":{"prompt":"check","assignmentId":"asg_recurring","cron":"*/30 * * * *"}}"#
        );
        for flag in [
            "--after",
            "--at",
            "--when-fact",
            "--predicate",
            "--after-turn",
            "--replace-queued",
            "--fallback-after",
        ] {
            assert!(
                crate::args::parse(
                    [
                        "wake",
                        "--session",
                        "recipient",
                        "--prompt",
                        "check",
                        "--cron",
                        "0 * * * *",
                        flag,
                        "1"
                    ]
                    .iter()
                    .map(|s| s.to_string())
                    .collect()
                )
                .is_err()
            );
        }
    }

    #[test]
    fn builds_byte_exact_wake_bodies_for_every_target() {
        assert_eq!(
            body(&[
                "wake",
                "--session",
                "agent:r",
                "--prompt",
                "go",
                "--after",
                "30s",
                "--key",
                "historically-ignored",
                "--as",
                "coder"
            ]),
            r#"{"as":"coder","verb":"wake","sessionKey":"agent:r","params":{"prompt":"go","afterMs":30000}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--role",
                "reviewer",
                "--prompt",
                "go",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"wake","role":"reviewer","params":{"prompt":"go"}}"#
        );

        assert_eq!(
            body(&[
                "wake",
                "--session",
                "agent:r",
                "--assignment",
                "asg_a",
                "--replace-queued",
                "--prompt",
                "new instruction",
                "--as",
                "coder"
            ]),
            r#"{"as":"coder","verb":"wake","sessionKey":"agent:r","params":{"prompt":"new instruction","assignmentId":"asg_a","replaceQueued":true}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--session",
                "agent:r",
                "--assignment",
                "asg_a",
                "--prompt",
                "review is ready",
                "--as",
                "coder"
            ]),
            r#"{"as":"coder","verb":"wake","sessionKey":"agent:r","params":{"prompt":"review is ready","assignmentId":"asg_a"}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--user",
                "nora",
                "--prompt",
                "go",
                "--at",
                "123",
                "--as-process",
                "cron"
            ]),
            r#"{"asProcess":"cron","verb":"wake","userId":"nora","params":{"prompt":"go","at":123}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--user",
                "nora",
                "--prompt",
                "go",
                "--at",
                "+1",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"wake","userId":"nora","params":{"prompt":"go","at":1}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--user",
                "nora",
                "--prompt",
                "go",
                "--at",
                "0x10",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"wake","userId":"nora","params":{"prompt":"go","at":16}}"#
        );
        assert_eq!(
            body(&[
                "wake", "--role", "owner", "--prompt", "finished", "--class", "fyi", "--as",
                "coder",
            ]),
            r#"{"as":"coder","verb":"wake","role":"owner","params":{"prompt":"finished","class":"fyi"}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--role",
                "owner",
                "--prompt",
                "extension",
                "--class",
                "kungfu:deploy-window",
                "--as",
                "coder",
            ]),
            r#"{"as":"coder","verb":"wake","role":"owner","params":{"prompt":"extension","class":"kungfu:deploy-window"}}"#
        );
        assert_eq!(
            args::parse(
                [
                    "wake", "--role", "owner", "--prompt", "go", "--class", "", "--as", "coder",
                ]
                .iter()
                .map(|value| (*value).to_owned())
                .collect()
            )
            .unwrap_err(),
            "--class requires a class name"
        );
    }

    #[test]
    fn builds_byte_exact_condition_wake_and_fact_bodies() {
        assert_eq!(
            body(&[
                "wake",
                "--role",
                "owner",
                "--when-fact",
                "build-finished",
                "--when-scope",
                "app",
                "--fallback-after",
                "2h",
                "--prompt",
                "re-read durable state",
                "--key",
                "wake-1",
                "--as-process",
                "ci",
            ]),
            r#"{"asProcess":"ci","verb":"wake","role":"owner","params":{"prompt":"re-read durable state","afterMs":7200000,"conditionKind":"build-finished","conditionScope":"app","idempotencyKey":"wake-1"}}"#
        );
        assert_eq!(
            body(&[
                "wake",
                "--session",
                "agent:owner",
                "--when-fact",
                "review-landed",
                "--at",
                "123",
                "--prompt",
                "decide what follows",
                "--as",
                "worker",
            ]),
            r#"{"as":"worker","verb":"wake","sessionKey":"agent:owner","params":{"prompt":"decide what follows","at":123,"conditionKind":"review-landed"}}"#
        );
        assert_eq!(
            body(&[
                "condition",
                "--kind",
                "build-finished",
                "--scope",
                "app",
                "--key",
                "fact-1",
                "--as-process",
                "ci",
            ]),
            r#"{"asProcess":"ci","verb":"condition","params":{"kind":"build-finished","scope":"app","idempotencyKey":"fact-1"}}"#
        );
        assert_eq!(
            body(&["condition", "--kind", "review-landed", "--as", "reviewer",]),
            r#"{"as":"reviewer","verb":"condition","params":{"kind":"review-landed"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_structured_wait_and_wait_verdict_bodies() {
        let predicate = r#"{"conditions":[{"fact":"assignment.state","op":"eq","value":"closed"}],"bindings":{"assignmentId":"asg_r"},"resolverRef":{"kind":"assignment","id":"asg_r"},"necessity":"needs output","verificationRef":{"kind":"assignment","id":"asg_v"}}"#;

        assert_eq!(
            body(&[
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
            ]),
            r#"{"as":"holder","verb":"wake","sessionKey":"agent:holder","params":{"prompt":"continue","afterMs":7200000,"predicate":{"bindings":{"assignmentId":"asg_r"},"conditions":[{"fact":"assignment.state","op":"eq","value":"closed"}],"necessity":"needs output","resolverRef":{"id":"asg_r","kind":"assignment"},"verificationRef":{"id":"asg_v","kind":"assignment"}},"assignmentId":"asg_a"}}"#
        );

        assert_eq!(
            body(&[
                "attest",
                "asg_v",
                "--kind",
                "verdict",
                "--verdict",
                "wait-verified",
                "--wait",
                "w_1",
                "--as",
                "verifier",
            ]),
            r#"{"as":"verifier","verb":"attest","params":{"assignmentId":"asg_v","kind":"verdict","verdictKind":"wait-verified","waitId":"w_1"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_spawn_and_identity_edit_bodies() {
        assert_eq!(
            body(&[
                "spawn",
                "--display",
                "Reviewer",
                "--name",
                "reviewer",
                "--archetype",
                "worker",
                "--harness",
                "codex",
                "--model",
                "gpt",
                "--effort",
                "high",
                "--context",
                "1m",
                "--host",
                "lab1",
                "--key",
                "k1",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"spawn","params":{"displayName":"Reviewer","idempotencyKey":"k1","archetype":"worker","harness":"codex","model":"gpt","effort":"high","context":"1m","handle":"reviewer","host":"lab1"}}"#
        );

        // A flag NAMED but left empty is a real selection — "the vendor's
        // default window", "no tier" — and it must cross as JSON null, not
        // vanish. Dropped here, the gateway reads silence and inherits the
        // default's context over the operator's explicit choice. The empty
        // flag is present-with-value; `nonempty` threw exactly those away.
        assert_eq!(
            body(&[
                "spawn",
                "--display",
                "Reviewer",
                "--archetype",
                "worker",
                "--harness",
                "codex",
                "--model",
                "gpt",
                "--context",
                "",
                "--key",
                "k1",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"spawn","params":{"displayName":"Reviewer","idempotencyKey":"k1","archetype":"worker","harness":"codex","model":"gpt","context":null}}"#
        );

        assert_eq!(
            body(&[
                "spawn",
                "--display",
                "Lane orchestrator",
                "--work-item",
                "wi_1",
                "--key",
                "spawn-lane",
                "--as",
                "pdo",
            ]),
            r#"{"as":"pdo","verb":"spawn","params":{"displayName":"Lane orchestrator","idempotencyKey":"spawn-lane","workItemId":"wi_1"}}"#
        );

        // …and an OMITTED flag still omits the key, or inheritance downstream
        // can never fire. The pair is what gives either one meaning.
        assert_eq!(
            body(&[
                "spawn",
                "--display",
                "Reviewer",
                "--archetype",
                "worker",
                "--harness",
                "codex",
                "--model",
                "gpt",
                "--key",
                "k1",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"spawn","params":{"displayName":"Reviewer","idempotencyKey":"k1","archetype":"worker","harness":"codex","model":"gpt"}}"#
        );
        let command = Command::IdentityEdit {
            identity: Identity::User("carla".to_owned()),
            idempotency_key: "identity-edit-1".to_owned(),
            archetype: "coder".to_owned(),
            manifest: false,
            skill: Some("swift".to_owned()),
            remove: false,
            content: Some("line one\nline two".to_owned()),
        };
        assert_eq!(
            build_request(&command).unwrap().body_json,
            r#"{"asUser":"carla","verb":"identity-edit","params":{"idempotencyKey":"identity-edit-1","archetype":"coder","manifest":false,"remove":false,"skill":"swift","content":"line one\nline two"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_artifact_bodies() {
        assert_eq!(
            body(&[
                "artifact-record",
                "--kind",
                "spec",
                "--title",
                "Banana design",
                "--path",
                "specs/banana.md",
                "--description",
                "Ratified design",
                "--work-item",
                "wi_1",
                "--sha256",
                "abc123",
                "--as",
                "writer",
            ]),
            r#"{"as":"writer","verb":"artifact-record","params":{"kind":"spec","title":"Banana design","originPath":"specs/banana.md","description":"Ratified design","workItemId":"wi_1","contentSha256":"abc123"}}"#
        );
        assert_eq!(
            body(&[
                "artifacts",
                "--work-item",
                "wi_1",
                "--session",
                "agent:writer:app",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"artifacts","params":{"workItemId":"wi_1","sessionKey":"agent:writer:app"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_assignment_bodies() {
        assert_eq!(
            body(&[
                "assign",
                "--subject",
                "continue",
                "--session",
                "agent:builder",
                "--succeeds",
                "asg_full",
            ]),
            r#"{"verb":"assign","sessionKey":"agent:builder","params":{"subject":"continue","succeedsAssignmentId":"asg_full"}}"#
        );
        assert_eq!(
            body(&[
                "dispatch",
                "--holder",
                "agent:builder",
                "--subject",
                "continue",
                "--brief",
                "Continue it.",
                "--succeeds",
                "asg_full",
            ]),
            r#"{"verb":"dispatch","sessionKey":"agent:builder","params":{"subject":"continue","brief":"Continue it.","succeedsAssignmentId":"asg_full"}}"#
        );
        assert_eq!(
            body(&[
                "assign",
                "--subject",
                "ship",
                "--role",
                "builder",
                "--key",
                "idem",
                "--work-item",
                "wi_1",
                "--reviews",
                "asg_parent",
                "--effect-kind",
                "policy",
                "--files",
                "[\"lib/a.ex\",\"test/a_test.exs\"]",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"assign","role":"builder","params":{"subject":"ship","idempotencyKey":"idem","workItemId":"wi_1","reviews":"asg_parent","effectKind":"policy","files":["lib/a.ex","test/a_test.exs"]}}"#
        );
        assert_eq!(
            body(&[
                "dispatch",
                "--holder",
                "agent:builder",
                "--subject",
                "ship",
                "--brief",
                "Please ship it.",
                "--work-item",
                "wi_1",
                "--effect-kind",
                "release",
                "--workdir-root",
                "checkout",
                "--key",
                "idem",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"dispatch","sessionKey":"agent:builder","params":{"subject":"ship","brief":"Please ship it.","workItemId":"wi_1","effectKind":"release","workdirRoot":"checkout","idempotencyKey":"idem"}}"#
        );

        assert_eq!(
            body(&["decision-requests", "--status", "open", "--as", "parent"]),
            r#"{"as":"parent","verb":"decision-requests","params":{"status":"open"}}"#
        );
        assert_eq!(
            body(&[
                "decision-request",
                "--request",
                "dr_12345678-1234-4234-9234-123456789abc",
                "--as",
                "parent",
            ]),
            r#"{"as":"parent","verb":"decision-request","params":{"request":"dr_12345678-1234-4234-9234-123456789abc"}}"#
        );
        assert_eq!(
            body(&[
                "operator-ask",
                "--question",
                "ship window?",
                "--note",
                "release train",
                "--options",
                "accept,wait",
                "--project",
                "Tightbeam",
                "--assignment",
                "asg_1",
                "--deadline",
                "2h",
                "--supersedes",
                "dr_old",
                "--as",
                "parent",
            ]),
            r#"{"as":"parent","verb":"operator-ask","params":{"question":"ship window?","note":"release train","options":[{"label":"accept"},{"label":"wait"}],"project":"Tightbeam","assignment_id":"asg_1","deadline":7200000,"supersedes":"dr_old"}}"#
        );
        assert_eq!(
            body(&[
                "operator-ask",
                "--question",
                "ship window?",
                "--project",
                "Tightbeam",
                "--work-item",
                "wi_1",
                "--as",
                "parent",
            ]),
            r#"{"as":"parent","verb":"operator-ask","params":{"question":"ship window?","project":"Tightbeam","work_item_id":"wi_1"}}"#
        );
        assert_eq!(
            body(&[
                "operator-ask",
                "--question",
                "continue?",
                "--note",
                "context",
                "--assignment",
                "asg_1"
            ]),
            r#"{"verb":"operator-ask","params":{"question":"continue?","note":"context","assignment_id":"asg_1"}}"#
        );
        assert_eq!(
            body(&[
                "operator-rule",
                "dr_1",
                "--decision",
                "accept",
                "--rationale",
                "ship 013 first",
                "--as-user",
                "nora",
            ]),
            r#"{"asUser":"nora","verb":"operator-rule","params":{"request":"dr_1","decision":"accept","rationale":"ship 013 first"}}"#
        );
        assert_eq!(
            body(&[
                "operator-withdraw",
                "dr_2",
                "--reason",
                "moot after 013",
                "--as",
                "parent",
            ]),
            r#"{"as":"parent","verb":"operator-withdraw","params":{"request":"dr_2","reason":"moot after 013"}}"#
        );
        assert_eq!(
            body(&[
                "revoke-assignment",
                "asg_1",
                "--as",
                "parent",
                "--reason",
                "superseded"
            ]),
            r#"{"as":"parent","verb":"revoke-assignment","params":{"assignmentId":"asg_1","reason":"superseded"}}"#
        );
        assert_eq!(
            body(&[
                "assignment-stop-turn",
                "asg_1",
                "--reason",
                "replace the stale turn",
                "--as",
                "parent",
            ]),
            r#"{"as":"parent","verb":"cancel","params":{"assignmentId":"asg_1","reason":"replace the stale turn"}}"#
        );
        assert_eq!(
            body(&["cancel-turn", "--session", "worker s_1"]),
            r#"{"verb":"cancel","sessionKey":"worker s_1","params":{}}"#
        );
        assert_eq!(
            body(&[
                "cancel-turn",
                "--session",
                "worker s_1",
                "--as-process",
                "automation"
            ]),
            r#"{"asProcess":"automation","verb":"cancel","sessionKey":"worker s_1","params":{}}"#
        );
        assert_eq!(
            body(&[
                "cancel-turn",
                "--session",
                "worker s_1",
                "--as-user",
                "owner",
            ]),
            r#"{"asUser":"owner","verb":"cancel","sessionKey":"worker s_1","params":{}}"#
        );
        assert_eq!(
            body(&[
                "reopen-assignment",
                "asg_1",
                "--reason",
                "continue work",
                "--as",
                "parent"
            ]),
            r#"{"as":"parent","verb":"reopen-assignment","params":{"assignmentId":"asg_1","reason":"continue work"}}"#
        );
        assert_eq!(
            body(&[
                "assignment-commitref-correct",
                "asg_1",
                "--commit-refs",
                r#"[{"repo":"node-a:/repo","remote":"git@example/repo","ref":"refs/heads/main","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]"#,
                "--evidence",
                "art_1",
                "--reason",
                "canonical historical backfill",
                "--key",
                "backfill-1",
                "--as",
                "parent",
            ]),
            r#"{"as":"parent","verb":"assignment-commitref-correct","params":{"assignmentId":"asg_1","commitRefs":[{"commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","ref":"refs/heads/main","remote":"git@example/repo","repo":"node-a:/repo"}],"reason":"canonical historical backfill","evidenceArtifactId":"art_1","idempotencyKey":"backfill-1"}}"#
        );
        assert_eq!(
            body(&[
                "assignments",
                "--session",
                "s1",
                "--state",
                "all",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"assignments","sessionKey":"s1","params":{"state":"all"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_assignment_get_bodies() {
        assert_eq!(
            body(&[
                "assignment-get",
                "assignment-example",
                "--fact-id",
                "42",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"assignment-get","params":{"assignmentId":"assignment-example","factId":42}}"#
        );
        assert_eq!(
            body(&["assignment-get", "assignment-example"]),
            r#"{"verb":"assignment-get","params":{"assignmentId":"assignment-example"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_attest_bodies() {
        assert_eq!(
            body(&[
                "attest",
                "asg_1",
                "--kind",
                "cannot-proceed",
                "--note",
                "waiting",
                "--release-fact-kind",
                "dependency-ready",
                "--release-fact-scope",
                "asg_1",
                "--release-fact-principal-ref",
                "session:holder",
                "--as",
                "builder",
            ]),
            r#"{"as":"builder","verb":"attest","params":{"assignmentId":"asg_1","kind":"cannot-proceed","note":"waiting","releaseFactKind":"dependency-ready","releaseFactScope":"asg_1","releaseFactPrincipalRef":"session:holder"}}"#
        );
        assert_eq!(
            body(&[
                "attest",
                "asg_1",
                "--kind",
                "completion",
                "--note",
                "ready",
                "--as",
                "builder",
            ]),
            r#"{"as":"builder","verb":"attest","params":{"assignmentId":"asg_1","kind":"completion","note":"ready"}}"#
        );
        assert_eq!(
            body(&[
                "attest",
                "asg_1",
                "--kind",
                "verdict",
                "--verdict",
                "verified",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"attest","params":{"assignmentId":"asg_1","kind":"verdict","verdictKind":"verified"}}"#
        );
        assert_eq!(
            body(&["attests", "asg_1", "--as", "reviewer"]),
            r#"{"as":"reviewer","verb":"attests","params":{"assignmentId":"asg_1"}}"#
        );
        assert_eq!(
            body(&["check-attest", "att_1", "--as", "reviewer"]),
            r#"{"as":"reviewer","verb":"check-attest","params":{"attestId":"att_1"}}"#
        );
        assert_eq!(
            body(&[
                "attest",
                "asg_1",
                "--kind",
                "completion",
                "--commit-refs",
                r#"[{"repo":"lab1:/src/repo","commit":"abc123"}]"#,
                "--as",
                "builder",
            ]),
            r#"{"as":"builder","verb":"attest","params":{"assignmentId":"asg_1","kind":"completion","commitRefs":[{"commit":"abc123","repo":"lab1:/src/repo"}]}}"#
        );
    }

    #[test]
    fn builds_byte_exact_work_item_handoff_and_existing_work_item_bodies() {
        assert_eq!(
            body(&[
                "work-item-handoff",
                "--work-item",
                "wi_1",
                "--delivery-owner",
                "agent:owner",
                "--brief",
                "Take delivery.",
            ]),
            r#"{"verb":"work-item-handoff","params":{"workItemId":"wi_1","deliveryOwnerSessionKey":"agent:owner","brief":"Take delivery."}}"#
        );
        assert_eq!(
            body(&[
                "work-item-handoff",
                "--title",
                "Ship",
                "--delivery-owner",
                "agent:owner",
                "--brief",
                "Take delivery.",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"work-item-handoff","params":{"title":"Ship","deliveryOwnerSessionKey":"agent:owner","brief":"Take delivery."}}"#
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_1",
                "--delivery-owner",
                "agent:owner"
            ]),
            r#"{"verb":"work-item-update","params":{"workItemId":"wi_1","deliveryOwnerSessionKey":"agent:owner"}}"#
        );
        assert_eq!(
            body(&["work-item-update", "wi_1", "--clear-delivery-owner"]),
            r#"{"verb":"work-item-update","params":{"workItemId":"wi_1","deliveryOwnerSessionKey":null}}"#
        );
        let sha = "a".repeat(64);
        let class_a_sha = "d4e8260c8a82faf07ab2659e1f317bef961441af6ba43a4b9d1ef62fa01d4b86";
        assert_eq!(
            body(&[
                "work-item-create",
                "--title",
                "Ship",
                "--spec-ref",
                "spec.md",
                "--spec-sha256",
                &sha,
                "--as-user",
                "carla",
            ]),
            format!(
                r#"{{"asUser":"carla","verb":"work-item-create","params":{{"title":"Ship","specRefName":"spec.md","specRefSha256":"{sha}"}}}}"#
            )
        );
        assert_eq!(
            body(&["work-item-get", "wi_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"work-item-get","params":{"workItemId":"wi_1"}}"#
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_1",
                "--body",
                "  Scope\n✓ \"ship\"\n",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"work-item-update","params":{"workItemId":"wi_1","body":"  Scope\n✓ \"ship\"\n"}}"#
        );
        assert_eq!(
            body(&["work-item-update", "wi_1", "--body=--clear-body"]),
            r#"{"verb":"work-item-update","params":{"workItemId":"wi_1","body":"--clear-body"}}"#
        );
        assert_eq!(
            body(&["work-item-update", "wi_1", "--body="]),
            r#"{"verb":"work-item-update","params":{"workItemId":"wi_1","body":""}}"#
        );
        assert_eq!(
            body(&["work-item-update", "wi_1", "--clear-body"]),
            r#"{"verb":"work-item-update","params":{"workItemId":"wi_1","body":null}}"#
        );

        assert_eq!(
            body(&["work-item-update", "wi_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"work-item-update","params":{"workItemId":"wi_1"}}"#
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_1",
                "--title",
                "Retitled",
                "--spec-sha256",
                &sha,
                "--as-user",
                "carla",
            ]),
            format!(
                r#"{{"asUser":"carla","verb":"work-item-update","params":{{"workItemId":"wi_1","title":"Retitled","specRefSha256":"{sha}"}}}}"#
            )
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_1",
                "--title",
                "Together",
                "--spec-ref",
                "governing.md",
                "--spec-sha256",
                &sha,
                "--priority",
                "7",
                "--as-user",
                "carla",
            ]),
            format!(
                r#"{{"asUser":"carla","verb":"work-item-update","params":{{"workItemId":"wi_1","title":"Together","specRefName":"governing.md","specRefSha256":"{sha}","priority":7}}}}"#
            )
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_6d418db1-26b4-4ad0-9886-86e757e93342",
                "--spec-ref",
                "patrol-failure-classification-and-escalation-v1.md",
                "--spec-sha256",
                class_a_sha,
                "--as-user",
                "carla",
            ]),
            format!(
                r#"{{"asUser":"carla","verb":"work-item-update","params":{{"workItemId":"wi_6d418db1-26b4-4ad0-9886-86e757e93342","specRefName":"patrol-failure-classification-and-escalation-v1.md","specRefSha256":"{class_a_sha}"}}}}"#
            )
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_1",
                "--clear-spec-ref",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"work-item-update","params":{"workItemId":"wi_1","specRefName":null,"specRefSha256":null}}"#
        );
        assert_eq!(
            body(&["work-item-trace", "wi_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"work-item-trace","params":{"workItemId":"wi_1"}}"#
        );
        assert_eq!(
            body(&[
                "work-item-create",
                "--title",
                "Ship",
                "--key",
                "k1",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"work-item-create","params":{"title":"Ship","idempotencyKey":"k1"}}"#
        );
        assert_eq!(
            body(&[
                "work-item-create",
                "--title",
                "Urgent",
                "--priority",
                "7",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"work-item-create","params":{"title":"Urgent","priority":7}}"#
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_1",
                "--priority",
                "2",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"work-item-update","params":{"workItemId":"wi_1","priority":2}}"#
        );
        assert_eq!(
            body(&[
                "work-item-update",
                "wi_1",
                "--clear-spec-ref",
                "--priority",
                "1",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"work-item-update","params":{"workItemId":"wi_1","specRefName":null,"specRefSha256":null,"priority":1}}"#
        );
        assert_eq!(
            body(&[
                "work-item-icebox",
                "wi_1",
                "--reason",
                "waiting on a decision",
                "--as-user",
                "fixture-user"
            ]),
            r#"{"asUser":"fixture-user","verb":"work-item-icebox","params":{"workItemId":"wi_1","reason":"waiting on a decision"}}"#
        );
        assert_eq!(
            body(&["work-item-reopen", "wi_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"work-item-reopen","params":{"workItemId":"wi_1"}}"#
        );
        assert_eq!(
            body(&["work-item-close", "wi_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"work-item-close","params":{"workItemId":"wi_1"}}"#
        );
        assert_eq!(
            body(&["work-item-close", "wi_1", "--reason", "superseded"]),
            r#"{"verb":"work-item-close","params":{"workItemId":"wi_1","reason":"superseded"}}"#
        );
        assert_eq!(
            body(&[
                "work-item-fail",
                "wi_1",
                "--reason",
                "cannot repro",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"work-item-fail","params":{"workItemId":"wi_1","reason":"cannot repro"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_durable_topline_bodies() {
        for (argv, expected) in [
            (
                &["toplines", "--state", "open", "--as-user", "carla"][..],
                r#"{"asUser":"carla","verb":"toplines","params":{"state":"open"}}"#,
            ),
            (
                &["topline", "tl_1", "--history", "--as-user", "carla"][..],
                r#"{"asUser":"carla","verb":"topline","params":{"toplineId":"tl_1","history":true}}"#,
            ),
            (
                &[
                    "topline-work-leave-unlinked",
                    "wi_1",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-work-leave-unlinked","params":{"workItemId":"wi_1","reason":"why","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-placement-list",
                    "--state",
                    "resolved",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-placement-list","params":{"state":"resolved"}}"#,
            ),
            (
                &[
                    "topline-create",
                    "--title",
                    "Ship",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-create","params":{"title":"Ship","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-update",
                    "tl_1",
                    "--title",
                    "Ship",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-update","params":{"toplineId":"tl_1","title":"Ship","reason":"why","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-close",
                    "tl_1",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-close","params":{"toplineId":"tl_1","reason":"why","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-reopen",
                    "tl_1",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-reopen","params":{"toplineId":"tl_1","reason":"why","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-link-work",
                    "tl_1",
                    "wi_1",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-link-work","params":{"toplineId":"tl_1","workItemId":"wi_1","reason":"why","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-unlink-work",
                    "tlm_1",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-unlink-work","params":{"membershipId":"tlm_1","reason":"why","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-concern-create",
                    "tl_1",
                    "--title",
                    "Risk",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-concern-create","params":{"toplineId":"tl_1","title":"Risk","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-concern-link-work",
                    "tlc_1",
                    "wi_1",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-concern-link-work","params":{"concernId":"tlc_1","workItemId":"wi_1","reason":"why","idempotencyKey":"k"}}"#,
            ),
            (
                &[
                    "topline-concern-unlink-work",
                    "tlc_1",
                    "wi_1",
                    "--reason",
                    "why",
                    "--key",
                    "k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"topline-concern-unlink-work","params":{"concernId":"tlc_1","workItemId":"wi_1","reason":"why","idempotencyKey":"k"}}"#,
            ),
        ] {
            assert_eq!(body(argv), expected);
        }
    }

    #[test]
    fn builds_byte_exact_config_bodies() {
        assert_eq!(
            body(&["config", "get", "default-archetype", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"config","params":{"action":"get","setting":"default-archetype"}}"#
        );
        assert_eq!(
            body(&[
                "config",
                "set",
                "default-archetype",
                "coder",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"config","params":{"action":"set","setting":"default-archetype","value":"coder"}}"#
        );
        assert_eq!(
            body(&["config", "get", "default-priority", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"config","params":{"action":"get","setting":"default-priority"}}"#
        );
        assert_eq!(
            body(&[
                "config",
                "set",
                "default-priority",
                "6",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"config","params":{"action":"set","setting":"default-priority","value":6}}"#
        );
    }

    #[test]
    fn builds_byte_exact_host_env_bodies() {
        assert_eq!(
            body(&[
                "host-env-set",
                "--host",
                "node-a",
                "--harness",
                "claude",
                "EXAMPLE_OVERLAY_VAR=example",
                "--as",
                "operator",
            ]),
            r#"{"as":"operator","verb":"host-env-set","params":{"host":"node-a","harness":"claude","name":"EXAMPLE_OVERLAY_VAR","value":"example"}}"#
        );
        assert_eq!(
            body(&[
                "host-env-list",
                "--host",
                "node-a",
                "--harness",
                "claude",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"host-env-list","params":{"host":"node-a","harness":"claude"}}"#
        );
        assert_eq!(
            body(&[
                "host-env-unset",
                "--host",
                "node-a",
                "--harness",
                "claude",
                "EXAMPLE_OVERLAY_VAR",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"host-env-unset","params":{"host":"node-a","harness":"claude","name":"EXAMPLE_OVERLAY_VAR"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_sentinel_bodies() {
        assert_eq!(
            body(&[
                "host-env-set",
                "--sentinel",
                "example-bundle/watch",
                "EXAMPLE_SETTING=example",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"host-env-set","params":{"sentinel":"example-bundle/watch","name":"EXAMPLE_SETTING","value":"example"}}"#
        );
        assert_eq!(
            body(&[
                "host-env-list",
                "--host",
                "example-host",
                "--sentinel",
                "watch",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"host-env-list","params":{"sentinel":"watch","host":"example-host"}}"#
        );
        assert_eq!(
            body(&[
                "host-env-unset",
                "--sentinel",
                "watch",
                "EXAMPLE_SETTING",
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"host-env-unset","params":{"sentinel":"watch","name":"EXAMPLE_SETTING"}}"#
        );
        assert_eq!(
            body(&["sentinel", "enable", "watch", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"sentinel-enable","params":{"name":"watch"}}"#
        );
        assert_eq!(
            body(&[
                "sentinel",
                "disable",
                "example-bundle/watch",
                "--as-user",
                "carla"
            ]),
            r#"{"asUser":"carla","verb":"sentinel-disable","params":{"name":"example-bundle/watch"}}"#
        );
        assert_eq!(
            body(&["sentinel", "list", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"sentinel-list","params":{}}"#
        );
        assert_eq!(
            body(&["sentinel", "events", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"sentinel-events","params":{}}"#
        );
        assert_eq!(
            body(&[
                "sentinel",
                "post",
                "--event",
                "sample/demo/ping",
                "--key",
                "event-id",
                "--detail",
                "channel=!a:x",
                "--detail",
                "text=a=b\nsecond",
                "--as-process",
                "watcher",
            ]),
            r#"{"asProcess":"watcher","verb":"sentinel-post","params":{"event":"sample/demo/ping","key":"event-id","detail":["channel=!a:x","text=a=b\nsecond"]}}"#
        );
        assert_eq!(
            body(&[
                "sentinel",
                "subscribe",
                "--event",
                "sample/demo/ping",
                "--where",
                "channel=!a:x",
                "--where",
                "who=@nora:x",
                "--as",
                "reader",
            ]),
            r#"{"as":"reader","verb":"sentinel-subscribe","params":{"event":"sample/demo/ping","where":["channel=!a:x","who=@nora:x"],"mode":"standing"}}"#
        );
        assert_eq!(
            body(&["sentinel", "subscriptions", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"sentinel-subscriptions","params":{}}"#
        );
        assert_eq!(
            body(&["sentinel", "unsubscribe", "sub_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"sentinel-unsubscribe","params":{"subscriptionId":"sub_1"}}"#
        );
        assert_eq!(
            body(&["kungfu", "setup", "example-bundle", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"kungfu-setup","params":{"name":"example-bundle"}}"#
        );
    }

    #[test]
    fn builds_byte_exact_host_toolchain_body() {
        assert_eq!(
            body(&[
                "host-toolchain-set",
                "--host",
                "node-a",
                "--dirs",
                r#"["/tools/one","/tools/two"]"#,
                "--as-user",
                "carla",
            ]),
            r#"{"asUser":"carla","verb":"host-toolchain-set","params":{"host":"node-a","dirs":["/tools/one","/tools/two"]}}"#
        );
    }

    #[test]
    fn onboarding_phase_names_the_machine_without_transporting_credentials() {
        let request = build_onboard_phase_request(
            &Identity::User("carla".to_owned()),
            "openai",
            "begin",
            "subscription",
            Some("work-1"),
            None,
            None,
            None,
        );

        assert_eq!(
            request.body_json,
            r#"{"asUser":"carla","verb":"onboard","params":{"provider":"openai","phase":"begin","kind":"subscription","machine":"work-1"}}"#
        );
        assert!(!request.body_json.contains("auth.json"));
        assert!(!request.body_json.contains("token"));

        // The api-key ceremony's conversation carries the KIND and nothing else
        // new. The key itself is staged on the host being onboarded and never
        // crosses the wire, exactly as the subscription credential never does.
        let keyed = build_onboard_phase_request(
            &Identity::User("carla".to_owned()),
            "anthropic",
            "finish",
            "apiKey",
            Some("work-1"),
            Some("lease-7"),
            None,
            None,
        );

        assert_eq!(
            keyed.body_json,
            r#"{"asUser":"carla","verb":"onboard","params":{"provider":"anthropic","phase":"finish","kind":"apiKey","machine":"work-1","leaseId":"lease-7"}}"#
        );
        assert!(!keyed.body_json.contains("sk-"));

        let daemon = build_onboard_phase_request(
            &Identity::User("carla".to_owned()),
            "opencode-go",
            "begin",
            "apiKey",
            None,
            None,
            None,
            Some("daemonCredential"),
        );
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&daemon.body_json).unwrap(),
            serde_json::json!({
                "asUser": "carla",
                "verb": "onboard",
                "params": {
                    "provider": "opencode-go",
                    "phase": "begin",
                    "kind": "apiKey",
                    "source": "daemonCredential"
                }
            })
        );
        assert!(!daemon.body_json.contains("fake-daemon-key"));
    }

    #[test]
    fn builds_byte_exact_bodies_for_all_remaining_dispatch_commands() {
        for (args, expected) in [
            (
                &["list", "--as", "coder"][..],
                r#"{"as":"coder","verb":"inspect","params":{}}"#,
            ),
            (
                &[
                    "retire",
                    "--session",
                    "agent:r",
                    "--key",
                    "retire-k",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"retire","sessionKey":"agent:r","params":{"idempotencyKey":"retire-k"}}"#,
            ),
            (
                &[
                    "retire",
                    "--session",
                    "agent:r",
                    "--keep-open-descendants",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"retire","sessionKey":"agent:r","params":{"keepOpenDescendants":true}}"#,
            ),
            (
                &[
                    "retire",
                    "--session",
                    "agent:r",
                    "--acknowledge-loss",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"retire","sessionKey":"agent:r","params":{"acknowledgeLoss":true}}"#,
            ),
            (
                &[
                    "retire",
                    "--session",
                    "agent:r",
                    "--dry-run",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"retire","sessionKey":"agent:r","params":{"dryRun":true}}"#,
            ),
            (
                &[
                    "role-bind",
                    "--role",
                    "product-office",
                    "--session",
                    "agent:successor",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"role-bind","params":{"name":"product-office","sessionKey":"agent:successor"}}"#,
            ),
            (
                &["cancel-wake", "wake-1", "--as-process", "cron"][..],
                r#"{"asProcess":"cron","verb":"wake","params":{"cancelWakeId":"wake-1"}}"#,
            ),
            (
                &["identity", "status", "--as-user", "carla"][..],
                r#"{"asUser":"carla","verb":"identity-status","params":{}}"#,
            ),
            (
                &["identity", "apply", "agent:coder:app", "--as-user", "carla"][..],
                r#"{"asUser":"carla","verb":"identity-apply","params":{"all":false,"sessionKey":"agent:coder:app"}}"#,
            ),
            (
                &[
                    "identity",
                    "repoint",
                    "agent:retired",
                    "default",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"identity-repoint","sessionKey":"agent:retired","params":{"archetype":"default"}}"#,
            ),
            (
                &["kungfu", "list", "--as-user", "carla"][..],
                r#"{"asUser":"carla","verb":"kungfu-list","params":{}}"#,
            ),
            (
                &[
                    "learn",
                    "agentic-engineering",
                    "--key",
                    "learn-1",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"learn","params":{"idempotencyKey":"learn-1","name":"agentic-engineering"}}"#,
            ),
            (
                &[
                    "unlearn",
                    "agentic-engineering",
                    "--key",
                    "unlearn-1",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"unlearn","params":{"idempotencyKey":"unlearn-1","name":"agentic-engineering"}}"#,
            ),
            (
                &[
                    "identity",
                    "relearn",
                    "--resolve",
                    "--key",
                    "relearn-1",
                    "--as-user",
                    "carla",
                ][..],
                r#"{"asUser":"carla","verb":"identity-relearn","params":{"idempotencyKey":"relearn-1","action":"resolve"}}"#,
            ),
        ] {
            assert_eq!(body(args), expected);
        }
    }

    #[test]
    fn discovery_prefers_complete_env_then_base_dir_then_tightbeam_home_then_home() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("tightbeam_cli_discovery_{unique}"));
        let configured = root.join("configured");
        let default = root.join(".tightbeam");
        fs::create_dir_all(&configured).unwrap();
        fs::create_dir_all(&default).unwrap();
        fs::write(
            configured.join("gateway.json"),
            r#"{"port":4321,"cliToken":"configured"}"#,
        )
        .unwrap();
        fs::write(
            default.join("gateway.json"),
            r#"{"port":9876,"cliToken":"default"}"#,
        )
        .unwrap();

        assert_eq!(
            discover_from(&configured),
            Ok(Endpoint {
                base: "http://127.0.0.1:4321".to_owned(),
                token: "configured".to_owned(),
                origin: Origin::Provisioned,
            })
        );

        let env = HashMap::from([
            ("TIGHTBEAM_URL".to_owned(), "https://gateway".to_owned()),
            ("TIGHTBEAM_TOKEN".to_owned(), "env-token".to_owned()),
            (
                "TIGHTBEAM_HOME".to_owned(),
                configured.display().to_string(),
            ),
        ]);
        assert_eq!(
            discover_with(|name| env.get(name).cloned(), &root, &root),
            Ok(Endpoint {
                base: "https://gateway".to_owned(),
                token: "env-token".to_owned(),
                origin: Origin::Named,
            })
        );

        for incomplete in [
            HashMap::from([
                ("TIGHTBEAM_URL".to_owned(), "https://incomplete".to_owned()),
                (
                    "TIGHTBEAM_HOME".to_owned(),
                    configured.display().to_string(),
                ),
            ]),
            HashMap::from([
                ("TIGHTBEAM_TOKEN".to_owned(), "incomplete".to_owned()),
                (
                    "TIGHTBEAM_HOME".to_owned(),
                    configured.display().to_string(),
                ),
            ]),
        ] {
            assert_eq!(
                discover_with(|name| incomplete.get(name).cloned(), &root, &root),
                Err(
                    "explicit gateway settings require both TIGHTBEAM_URL and TIGHTBEAM_TOKEN"
                        .to_owned()
                )
            );
        }

        let env = HashMap::from([(
            "TIGHTBEAM_HOME".to_owned(),
            configured.display().to_string(),
        )]);
        assert_eq!(
            discover_with(|name| env.get(name).cloned(), &root, &root),
            Ok(Endpoint {
                base: "http://127.0.0.1:4321".to_owned(),
                token: "configured".to_owned(),
                origin: Origin::Provisioned,
            })
        );

        // The production failure, as a test: with TIGHTBEAM_BASE_DIR naming the org --
        // the variable the README documents and both service units set -- discovery
        // must read THAT gateway.json. It read ~/.tightbeam's instead, so `tightbeam
        // onboard` dialled a pre-existing org's port while its own gateway served
        // elsewhere. Both variables set, disagreeing, is the case that matters:
        // BASE_DIR wins, exactly as Tightbeam.BaseDir resolves it.
        let env = HashMap::from([
            (
                "TIGHTBEAM_BASE_DIR".to_owned(),
                configured.display().to_string(),
            ),
            ("TIGHTBEAM_HOME".to_owned(), default.display().to_string()),
        ]);
        assert_eq!(
            discover_with(|name| env.get(name).cloned(), &root, &root),
            Ok(Endpoint {
                base: "http://127.0.0.1:4321".to_owned(),
                token: "configured".to_owned(),
                origin: Origin::Provisioned,
            })
        );

        assert_eq!(
            discover_with(|_| None, &root, &root),
            Ok(Endpoint {
                base: "http://127.0.0.1:9876".to_owned(),
                token: "default".to_owned(),
                origin: Origin::Provisioned,
            })
        );
        let env = HashMap::from([("TIGHTBEAM_HOME".to_owned(), String::new())]);
        assert_eq!(
            gateway_config_path(&|name| env.get(name).cloned(), &root),
            PathBuf::from("gateway.json")
        );
        fs::remove_dir_all(root).unwrap();
    }

    // A satellite's gateway.json names a URL, because the gateway is not on that
    // machine. The gateway host's own file carries a port and nothing else, and
    // 127.0.0.1 is right there and only there. A freshly assimilated satellite had
    // no endpoint at all: `tightbeam onboard` on it died with ENOENT on
    // gateway.json, and copying the gateway's file over would have pointed the
    // satellite's operator at the satellite's own localhost.
    #[test]
    fn a_satellite_gateway_file_names_its_url_and_the_gateway_host_keeps_the_port_form() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("tightbeam_cli_satellite_{unique}"));
        let satellite = root.join("satellite");
        let gateway = root.join("gateway");
        fs::create_dir_all(&satellite).unwrap();
        fs::create_dir_all(&gateway).unwrap();
        fs::write(
            satellite.join("gateway.json"),
            r#"{"url":"http://gateway.example:11373","cliToken":"tbc_org"}"#,
        )
        .unwrap();
        fs::write(
            gateway.join("gateway.json"),
            r#"{"port":11373,"cliToken":"tbc_org"}"#,
        )
        .unwrap();

        assert_eq!(
            discover_from(&satellite),
            Ok(Endpoint {
                base: "http://gateway.example:11373".to_owned(),
                token: "tbc_org".to_owned(),
                origin: Origin::Provisioned,
            })
        );
        assert_eq!(
            discover_from(&gateway),
            Ok(Endpoint {
                base: "http://127.0.0.1:11373".to_owned(),
                token: "tbc_org".to_owned(),
                origin: Origin::Provisioned,
            })
        );
        fs::remove_dir_all(root).unwrap();
    }

    // RECORDED REALITY, not a chosen fixture: `Placement.provision_endpoint` writes
    // TIGHTBEAM_ADVERTISED_URL verbatim, and that value is the WEBSOCKET url -- in
    // production, `ws://gateway.example:11373`. This base is the root of an HTTP path
    // (`/agent/dispatch`), and the http client rejects the scheme outright with
    // "Unknown Scheme: unknown scheme 'ws'", so every satellite ceremony died on the
    // one url a real gateway ever writes. The sibling fixtures above hardcode
    // `http://` and can never catch it: they encode an assumption production
    // violates. One host, one wire, two schemes -- the transport is the websocket's,
    // the dispatch path is HTTP's.
    #[test]
    fn a_satellite_url_written_as_a_websocket_scheme_dispatches_over_http() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("tightbeam_cli_ws_scheme_{unique}"));
        let cases = [
            (
                "ws",
                "ws://gateway.example:11373",
                "http://gateway.example:11373",
            ),
            (
                "wss",
                "wss://gateway.example:11373",
                "https://gateway.example:11373",
            ),
            // http and https are already the dispatch scheme and pass through whole.
            (
                "http",
                "http://gateway.example:11373",
                "http://gateway.example:11373",
            ),
            (
                "https",
                "https://gateway.example:11373",
                "https://gateway.example:11373",
            ),
        ];
        for (name, written, expected) in cases {
            let dir = root.join(name);
            fs::create_dir_all(&dir).unwrap();
            // The WHOLE shape a live gateway writes, `machine` included -- confirmed
            // reproduced on every provisioning pass, including a fresh re-assimilate.
            // A fixture that drops a field production always writes is a fixture that
            // can stop matching without anything failing.
            fs::write(
                dir.join("gateway.json"),
                format!(r#"{{"url":"{written}","cliToken":"tbc_org","machine":"work-1"}}"#),
            )
            .unwrap();

            assert_eq!(
                discover_from(&dir),
                Ok(Endpoint {
                    base: expected.to_owned(),
                    token: "tbc_org".to_owned(),
                    origin: Origin::Provisioned,
                }),
                "{name}"
            );
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn explicit_endpoint_precedes_sessions_and_sessions_precede_gateway() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("tightbeam_cli_session_{unique}"));
        let ancestor = root.join("ancestor");
        let cwd = ancestor.join("work").join("nested");
        let configured = root.join("configured");
        for directory in [&cwd, &configured] {
            fs::create_dir_all(directory).unwrap();
        }
        fs::write(
            ancestor.join(".tightbeam-session"),
            r#"{"url":"https://ancestor-session","token":"ancestor-token"}"#,
        )
        .unwrap();
        fs::write(
            ancestor.join("work").join(".tightbeam-session"),
            r#"{"url":"https://nearest-session","token":"nearest-token"}"#,
        )
        .unwrap();
        fs::write(
            configured.join("gateway.json"),
            r#"{"port":4321,"cliToken":"configured"}"#,
        )
        .unwrap();

        let env = HashMap::from([
            ("TIGHTBEAM_URL".to_owned(), "https://env-gateway".to_owned()),
            ("TIGHTBEAM_TOKEN".to_owned(), "env-token".to_owned()),
            (
                "TIGHTBEAM_HOME".to_owned(),
                configured.display().to_string(),
            ),
        ]);
        let expected = Endpoint {
            base: "https://env-gateway".to_owned(),
            token: "env-token".to_owned(),
            origin: Origin::Named,
        };
        assert_eq!(
            discover_with(|name| env.get(name).cloned(), &cwd, &root),
            Ok(expected.clone())
        );
        let session_env = HashMap::from([(
            "TIGHTBEAM_HOME".to_owned(),
            configured.display().to_string(),
        )]);
        assert_eq!(
            discover_with(|name| session_env.get(name).cloned(), &cwd, &root),
            Ok(Endpoint {
                base: "https://nearest-session".to_owned(),
                token: "nearest-token".to_owned(),
                origin: Origin::Session(ancestor.join("work").join(".tightbeam-session")),
            })
        );

        for marker in [
            r#"{"url":"https://nearest-session","token":"nearest-token"}"#,
            "{",
        ] {
            fs::write(ancestor.join("work").join(".tightbeam-session"), marker).unwrap();
            for variable in ["TIGHTBEAM_URL", "TIGHTBEAM_TOKEN"] {
                let partial = HashMap::from([(variable.to_owned(), "explicit".to_owned())]);
                assert_eq!(
                    discover_with(|name| partial.get(name).cloned(), &cwd, &root),
                    Err(
                        "explicit gateway settings require both TIGHTBEAM_URL and TIGHTBEAM_TOKEN"
                            .to_owned()
                    )
                );
            }
        }

        fs::write(ancestor.join("work").join(".tightbeam-session"), "{").unwrap();
        assert_eq!(
            discover_with(|name| env.get(name).cloned(), &cwd, &root),
            Ok(expected)
        );
        let bounded_env = HashMap::from([
            (
                "TIGHTBEAM_HOME".to_owned(),
                configured.display().to_string(),
            ),
            (
                "TIGHTBEAM_SESSION_DISCOVERY_ROOT".to_owned(),
                cwd.display().to_string(),
            ),
        ]);
        for directory in [&cwd, &configured] {
            assert_eq!(
                discover_with(|name| bounded_env.get(name).cloned(), directory, &root),
                Ok(Endpoint {
                    base: "http://127.0.0.1:4321".to_owned(),
                    token: "configured".to_owned(),
                    origin: Origin::Provisioned
                })
            );
        }
        let error = discover_with(|name| session_env.get(name).cloned(), &cwd, &root).unwrap_err();
        assert!(error.starts_with("malformed session file"));
        assert!(
            error.contains(
                &ancestor
                    .join("work")
                    .join(".tightbeam-session")
                    .display()
                    .to_string()
            )
        );

        fs::remove_dir_all(root).unwrap();
    }

    // MIRROR of `a_satellite_url_written_as_a_websocket_scheme_dispatches_over_http`,
    // one call-site over. That test guards gateway.json's reader; this guards the
    // SESSION-CREDENTIAL reader. A satellite's `.tightbeam-session` carries the
    // gateway's ADVERTISED (websocket) url, so the first agent to file from a
    // satellite hit "Unknown Scheme: unknown scheme 'ws'" rooting `/agent/dispatch`
    // -- `discover_session_from` handed the ws:// base through untouched while the
    // gateway.json reader (815d27e) normalized it. One url, two readers; 815d27e
    // fixed one. The sibling session test above hardcodes https:// and can never
    // catch this: its warning that fixtures encoding an assumption production
    // violates cannot fail came true here, one call-site over.
    #[test]
    fn a_session_url_written_as_a_websocket_scheme_dispatches_over_http() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("tightbeam_cli_session_ws_{unique}"));
        let cases = [
            ("ws", "ws://node-a:11373", "http://node-a:11373"),
            ("wss", "wss://node-a:11373", "https://node-a:11373"),
            // http and https are already the dispatch scheme and pass through whole.
            ("http", "http://node-a:11373", "http://node-a:11373"),
            ("https", "https://node-a:11373", "https://node-a:11373"),
        ];
        for (name, written, expected) in cases {
            let dir = root.join(name);
            fs::create_dir_all(&dir).unwrap();
            let session = dir.join(".tightbeam-session");
            fs::write(
                &session,
                format!(r#"{{"url":"{written}","token":"tbs_org"}}"#),
            )
            .unwrap();

            assert_eq!(
                discover_session_from(&dir),
                Ok(Some(Endpoint {
                    base: expected.to_owned(),
                    token: "tbs_org".to_owned(),
                    origin: Origin::Session(session),
                })),
                "{name}"
            );
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn identity_apply_all_asks_for_bounded_steps_and_resumes_from_the_cursor() {
        use std::cell::RefCell;

        let bodies = RefCell::new(Vec::new());
        run_with(
            Command::IdentityApply {
                identity: Identity::User("carla".to_owned()),
                session_key: None,
                all: true,
            },
            || {
                Ok(Endpoint {
                    base: "https://gateway.test".to_owned(),
                    token: "tbc_test".to_owned(),
                    origin: Origin::Provisioned,
                })
            },
            |_endpoint, request, deadline| {
                assert_eq!(deadline, None);
                bodies.borrow_mut().push(request.body_json.clone());
                let cursor = if bodies.borrow().len() == 1 {
                    serde_json::json!("next-step")
                } else {
                    Value::Null
                };
                Ok(Some(serde_json::json!({
                    "status": "complete",
                    "complete": true,
                    "identityRevision": "rev-1",
                    "targetSessionKeys": [],
                    "applied": [],
                    "results": [],
                    "total": 0,
                    "cursor": cursor,
                })))
            },
            |_, _| panic!("harness loader must not be called"),
        )
        .unwrap();

        assert_eq!(
            *bodies.borrow(),
            vec![
                r#"{"asUser":"carla","verb":"identity-apply","params":{"all":true,"limit":100}}"#,
                r#"{"asUser":"carla","verb":"identity-apply","params":{"all":true,"limit":100,"cursor":"next-step"}}"#,
            ]
        );
    }

    #[test]
    fn bare_identity_builds_no_override_and_requires_a_session_file_before_network() {
        assert_eq!(body(&["list"]), r#"{"verb":"inspect","params":{}}"#);

        run_with(
            Command::List {
                identity: Identity::Session,
            },
            || {
                Ok(Endpoint {
                    base: "https://session-gateway".to_owned(),
                    token: "tbs_discovered".to_owned(),
                    origin: Origin::Session(PathBuf::from("/work/.tightbeam-session")),
                })
            },
            |endpoint, request, deadline| {
                assert_eq!(deadline, None);
                assert_eq!(endpoint.token, "tbs_discovered");
                assert_eq!(request.body_json, r#"{"verb":"inspect","params":{}}"#);
                Ok(None)
            },
            |_, _| panic!("harness loader must not be called"),
        )
        .unwrap();

        let cwd = PathBuf::from("/tmp/tightbeam-no-session");
        let endpoint = Endpoint {
            base: "http://127.0.0.1:1".to_owned(),
            token: "tbc_test".to_owned(),
            origin: Origin::Provisioned,
        };
        let error = run_with(
            Command::List {
                identity: Identity::Session,
            },
            || Ok(endpoint),
            |_, _, _| panic!("network sender must not be called"),
            |_, _| panic!("harness loader must not be called"),
        )
        .unwrap_err();

        assert_eq!(error, identity_required(&std::env::current_dir().unwrap()));
        assert!(identity_required(&cwd).contains(
            "no .tightbeam-session was found walking up from '/tmp/tightbeam-no-session' to the filesystem root"
        ));
    }

    /// Serialises the tests that mutate `TIGHTBEAM_MACHINE`.
    ///
    /// The environment is process-global and cargo runs tests in threads, so two tests
    /// setting and restoring the same variable interleave: one restores while the other is
    /// mid-run, and the loser reads a value it never set. Neither test is wrong on its own,
    /// which is why this failed only under parallelism and only sometimes.
    static MACHINE_ENV: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn onboarding_discovers_once_and_keeps_every_phase_on_that_endpoint() {
        use std::cell::{Cell, RefCell};

        let staging = std::env::temp_dir().join(format!(
            "tightbeam-onboard-endpoint-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = fs::remove_dir_all(&staging);
        fs::create_dir_all(&staging).unwrap();
        // The stub codex below is `true`: it exits zero and writes nothing, which is the
        // shape of a CANCELLED device-code login, and the openai leg now refuses it. This
        // test is about endpoints rather than credentials, so it stages the credential the
        // real ceremony would have produced and lets the phases run. Do not delete this as
        // setup noise -- without it the run cancels and never reaches `finish`.
        fs::write(staging.join("auth.json"), br#"{"tokens":{}}"#).unwrap();
        let _env = MACHINE_ENV
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let prior_machine = std::env::var_os("TIGHTBEAM_MACHINE");
        unsafe {
            std::env::set_var("TIGHTBEAM_MACHINE", "fixture-machine");
        }

        let gateway = "https://one-gateway.test".to_owned();
        let discoveries = Cell::new(0);
        let calls = RefCell::new(Vec::new());
        let catalog_calls = RefCell::new(Vec::new());
        let result = run_with(
            Command::Onboard {
                identity: Identity::User("carla".to_owned()),
                owner_user_id: Some("carla".to_owned()),
                provider: "openai".to_owned(),
                api_key: false,
                daemon_credential: false,
                endpoint: None,
                provider_name: None,
                hostname: None,
                remote: None,
                account: None,
                label: None,
            },
            || {
                discoveries.set(discoveries.get() + 1);
                Ok(Endpoint {
                    base: gateway.clone(),
                    token: "tbc_one".to_owned(),
                    origin: Origin::Provisioned,
                })
            },
            |endpoint, request, deadline| {
                let body: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
                assert_eq!(body["params"]["ownerUserId"], "carla");
                let phase = if request.body_json.contains(r#""phase":"begin""#) {
                    "begin"
                } else if request.body_json.contains(r#""phase":"finish""#) {
                    "finish"
                } else {
                    panic!("unexpected onboarding request: {}", request.body_json);
                };
                calls
                    .borrow_mut()
                    .push((endpoint.base.clone(), phase, deadline.is_some()));
                if phase == "begin" {
                    Ok(Some(serde_json::json!({
                        "stagingPath": staging,
                        "leaseId": "lease-7",
                        "leaseTtlMs": 60_000
                    })))
                } else {
                    // What the gateway actually answers a finish with
                    // (gateway.ex:2495). This used to be `Ok(None)`, which the CLI read as
                    // success -- so this test asserted, and protected, the defect that a
                    // transport 2xx counts as the gateway confirming an install.
                    Ok(Some(serde_json::json!({
                        "provider": "openai",
                        "credentialKind": "subscription",
                        "status": "onboarded"
                    })))
                }
            },
            |endpoint, deadline| {
                catalog_calls
                    .borrow_mut()
                    .push((endpoint.base.clone(), deadline));
                Ok(Some(crate::harnesses::HarnessCatalog {
                    harnesses: vec![crate::harnesses::HarnessProjection {
                        satellite: true,
                        providers: None,
                        wire_name: "codex".to_owned(),
                        install_package: "codex-acp".to_owned(),
                        cli_binary: "true".to_owned(),
                        process_markers: vec!["codex".to_owned()],
                    }],
                }))
            },
        );

        match prior_machine {
            Some(value) => unsafe { std::env::set_var("TIGHTBEAM_MACHINE", value) },
            None => unsafe { std::env::remove_var("TIGHTBEAM_MACHINE") },
        }
        let _ = fs::remove_dir_all(&staging);

        result.unwrap();
        assert_eq!(discoveries.get(), 1);
        let catalog_calls = catalog_calls.into_inner();
        assert_eq!(catalog_calls.len(), 1);
        assert_eq!(catalog_calls[0].0, gateway);
        assert_eq!(
            calls.into_inner(),
            vec![(gateway.clone(), "begin", false), (gateway, "finish", true),]
        );
    }

    /// A 2xx is the transport saying it arrived, not the gateway saying it installed.
    ///
    /// The same mistake as reading a codex exit code as "a credential was produced", one
    /// layer out. `parse_response` answers `Ok(None)` for a success with no `result`, so
    /// before this every 2xx reached `Ok(())` and the CLI reported a completed onboarding
    /// the gateway had never confirmed. The stub here returns exactly that: a finish that
    /// succeeds at the transport and says nothing.
    ///
    /// Today's gateway cannot send it. It is checked because the CLI and the gateway are
    /// versioned and shipped separately, and the CLI is the half that has to survive
    /// meeting a version of the other that answers differently.
    #[test]
    fn a_finish_the_gateway_never_confirmed_is_refused_and_cancelled() {
        use std::cell::RefCell;

        let staging = std::env::temp_dir().join(format!(
            "tightbeam-onboard-unconfirmed-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = fs::remove_dir_all(&staging);
        fs::create_dir_all(&staging).unwrap();
        fs::write(staging.join("auth.json"), br#"{"tokens":{}}"#).unwrap();
        let _env = MACHINE_ENV
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let prior_machine = std::env::var_os("TIGHTBEAM_MACHINE");
        unsafe {
            std::env::set_var("TIGHTBEAM_MACHINE", "fixture-machine");
        }

        let phases = RefCell::new(Vec::new());
        let result = run_with(
            Command::Onboard {
                identity: Identity::User("carla".to_owned()),
                owner_user_id: None,
                provider: "openai".to_owned(),
                api_key: false,
                daemon_credential: false,
                endpoint: None,
                provider_name: None,
                hostname: None,
                remote: None,
                account: None,
                label: None,
            },
            || {
                Ok(Endpoint {
                    base: "https://gateway.test".to_owned(),
                    token: "tbc_one".to_owned(),
                    origin: Origin::Provisioned,
                })
            },
            |_, request, _| {
                let phase = if request.body_json.contains(r#""phase":"begin""#) {
                    "begin"
                } else if request.body_json.contains(r#""phase":"finish""#) {
                    "finish"
                } else {
                    "cancel"
                };
                phases.borrow_mut().push(phase);
                match phase {
                    "begin" => Ok(Some(serde_json::json!({
                        "stagingPath": staging,
                        "leaseId": "lease-7",
                        "leaseTtlMs": 60_000
                    }))),
                    // 2xx, no result. The transport succeeded and the gateway said nothing.
                    _ => Ok(None),
                }
            },
            |_, _| {
                Ok(Some(crate::harnesses::HarnessCatalog {
                    harnesses: vec![crate::harnesses::HarnessProjection {
                        satellite: true,
                        providers: None,
                        wire_name: "codex".to_owned(),
                        install_package: "codex-acp".to_owned(),
                        cli_binary: "true".to_owned(),
                        process_markers: vec!["codex".to_owned()],
                    }],
                }))
            },
        );

        match prior_machine {
            Some(value) => unsafe { std::env::set_var("TIGHTBEAM_MACHINE", value) },
            None => unsafe { std::env::remove_var("TIGHTBEAM_MACHINE") },
        }
        let _ = fs::remove_dir_all(&staging);

        let error = result.unwrap_err();
        assert!(error.contains("did not confirm"), "{error}");
        assert!(error.contains("doctor"), "no way forward offered: {error}");
        assert_eq!(
            phases.into_inner(),
            vec!["begin", "finish", "cancel"],
            "an unconfirmed finish must release the lease rather than leave it open"
        );
    }

    /// The one condition, at the seam, without the ceremony around it.
    #[test]
    fn only_an_onboarded_status_counts_as_a_finished_onboarding() {
        use crate::ceremonies::onboarded_outcome;

        let confirmed = serde_json::json!({"provider": "openai", "status": "onboarded"});
        assert_eq!(onboarded_outcome(Some(confirmed.clone())), Ok(confirmed));

        for unconfirmed in [
            None,
            Some(serde_json::json!({})),
            Some(serde_json::json!(null)),
            Some(serde_json::json!({"status": "pending"})),
            Some(serde_json::json!({"provider": "openai"})),
        ] {
            let error = onboarded_outcome(unconfirmed.clone()).unwrap_err();
            assert!(
                error.contains("did not confirm"),
                "{unconfirmed:?} was accepted as a finished onboarding"
            );
        }
    }

    #[test]
    fn an_expired_deadline_refuses_gateway_io_as_lease_expiry() {
        use std::time::{Duration, Instant};

        let endpoint = Endpoint {
            base: "http://127.0.0.1:1".to_owned(),
            token: "tbc_test".to_owned(),
            origin: Origin::Provisioned,
        };
        let request = build_onboard_phase_request(
            &Identity::User("carla".to_owned()),
            "openai",
            "finish",
            "subscription",
            Some("work-1"),
            None,
            None,
            None,
        );
        let error = send_to_with_deadline(
            &endpoint,
            &request,
            Some(Instant::now() - Duration::from_millis(1)),
        )
        .unwrap_err();

        assert!(error.contains("onboarding lease expired"), "{error}");
    }

    #[test]
    fn ordinary_dispatch_times_out_when_the_gateway_accepts_but_never_replies() {
        use std::io::{BufRead, BufReader};
        use std::net::TcpListener;
        use std::sync::mpsc;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = Endpoint {
            base: format!("http://{}", listener.local_addr().unwrap()),
            token: "test-token".to_owned(),
            origin: Origin::Provisioned,
        };
        let (release, held) = mpsc::channel();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut lines = BufReader::new(stream).lines();
            assert!(
                lines
                    .next()
                    .unwrap()
                    .unwrap()
                    .starts_with("POST /agent/dispatch ")
            );
            let request_id = lines
                .by_ref()
                .map(Result::unwrap)
                .take_while(|line| !line.is_empty())
                .find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case("x-tightbeam-request-id")
                        .then(|| value.trim().to_owned())
                })
                .expect("the mutation carries a request ID");
            held.recv_timeout(Duration::from_secs(5)).unwrap();
            request_id
        });

        let base = std::env::temp_dir().join(format!(
            "tightbeam-dispatch-deadline-{}",
            std::process::id()
        ));
        let mut request = build_request(&parse(&[
            "wake",
            "--session",
            "agent:fixture",
            "--prompt",
            "fixture",
        ]))
        .unwrap();
        request.receipt_base_override = Some(base.clone());
        let error = send_with_gateway_timeout(
            &endpoint,
            &request,
            Instant::now(),
            Duration::from_millis(200),
        )
        .unwrap_err();
        release.send(()).unwrap();
        let request_id = server.join().unwrap();
        let (human, machine) = readings(&error);
        let receipt = fs::read_to_string(base.join("diagnostics/cli-transport-v1.log")).unwrap();
        fs::remove_dir_all(base).unwrap();
        let receipt: Value = serde_json::from_str(&receipt).unwrap();

        assert!(human.contains("timed out"), "{human}");
        assert_eq!(machine["attempt"]["requestId"], request_id);
        assert_eq!(machine["attempt"]["diagnostic"]["cause"], "request_timeout");
        assert_eq!(machine["attempt"]["diagnostic"]["effectState"], "unknown");
        assert_eq!(machine["attempt"]["receipt"], "recorded");
        assert_eq!(receipt["request_id"], request_id);
    }

    #[test]
    fn deadline_after_gateway_io_keeps_the_id_and_writes_one_receipt() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;

        for reply in [true, false] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let endpoint = Endpoint {
                base: format!("http://{}", listener.local_addr().unwrap()),
                token: "test-token".to_owned(),
                origin: Origin::Provisioned,
            };
            let server = std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(5)))
                    .unwrap();
                let mut reader = BufReader::new(&mut stream);
                let mut request_id = None;
                loop {
                    let mut line = String::new();
                    assert_ne!(reader.read_line(&mut line).unwrap(), 0);
                    if line.trim().is_empty() {
                        break;
                    }
                    if let Some((name, value)) = line.split_once(':') {
                        if name.eq_ignore_ascii_case("x-tightbeam-request-id") {
                            request_id = Some(value.trim().to_owned());
                        }
                    }
                }
                if reply {
                    stream
                        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 13\r\n\r\n{\"result\":{}}")
                        .unwrap();
                }
                request_id.unwrap()
            });
            let base = std::env::temp_dir().join(format!(
                "tightbeam-dispatch-handoff-{}-{reply}",
                std::process::id()
            ));
            let mut request = build_request(&parse(&[
                "wake",
                "--session",
                "agent:fixture",
                "--prompt",
                "fixture",
            ]))
            .unwrap();
            request.receipt_base_override = Some(base.clone());
            let state = Mutex::default();
            let budget = Duration::from_secs(3);
            let result = send_to_with_attempt_state(
                &endpoint,
                &request,
                GatewayBudget::Default(budget),
                &state,
            );
            assert_eq!(result.is_ok(), reply, "{result:?}");

            // Force the caller's deadline branch after I/O finishes, before
            // it accepts the worker result. No scheduler timing is needed.
            let (_, machine) = readings(&expire_gateway_attempt(&request, budget, &state));
            let request_id = server.join().unwrap();
            assert_eq!(machine["attempt"]["requestId"], request_id);
            assert_eq!(machine["attempt"]["receipt"], "recorded");
            let receipt =
                fs::read_to_string(base.join("diagnostics/cli-transport-v1.log")).unwrap();
            fs::remove_dir_all(base).unwrap();
            let receipt: Value = serde_json::from_str(&receipt).unwrap();
            assert_eq!(receipt["request_id"], request_id);
        }
    }

    /// The human sentence and the JSON line of one rendered gateway failure.
    fn readings(error: &str) -> (String, Value) {
        let (human, machine) = error.rsplit_once('\n').expect("two readings");
        (
            human.to_owned(),
            serde_json::from_str(machine).expect("machine line is JSON"),
        )
    }

    #[test]
    fn dispatch_body_reader_preserves_total_and_read_deadlines() {
        use std::io::{BufRead, BufReader, Write};

        for total_deadline in [true, false] {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let address = listener.local_addr().unwrap();
            let (release, held) = std::sync::mpsc::channel();
            let server = std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(5)))
                    .unwrap();
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                loop {
                    let mut line = String::new();
                    assert!(reader.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" {
                        break;
                    }
                }
                stream
                    .write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{",
                    )
                    .unwrap();
                // Hold the connection open: only the reader's configured
                // deadline, not EOF or a JSON parser, can end this read.
                held.recv_timeout(Duration::from_secs(10)).unwrap();
            });
            let builder = ureq::AgentBuilder::new();
            let builder = if total_deadline {
                builder.timeout(Duration::from_secs(1))
            } else {
                builder.timeout_read(Duration::from_secs(1))
            };
            let response = builder
                .build()
                .get(&format!("http://{address}/body"))
                .call()
                .unwrap();
            let result = read_dispatch_body(response);
            release.send(()).unwrap();
            server.join().unwrap();
            assert!(matches!(
                result.unwrap_err().kind(),
                std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
            ));
        }
    }

    fn local_response(
        status: u16,
        body: impl Into<String>,
        declared_body_bytes: usize,
    ) -> (Endpoint, std::thread::JoinHandle<()>) {
        use std::io::{Read, Write};

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let body = body.into();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(std::time::Duration::from_secs(5)))
                .unwrap();
            // Drain the full POST before replying; one TCP read may stop after
            // headers and make the intended body-read case a transport failure.
            let mut request = Vec::new();
            loop {
                let mut chunk = [0_u8; 1024];
                let read = stream.read(&mut chunk).unwrap();
                assert!(read > 0, "client closed before completing its request");
                request.extend_from_slice(&chunk[..read]);
                assert!(request.len() < 8192, "unexpected unbounded test request");

                let Some(header_end) = request.windows(4).position(|part| part == b"\r\n\r\n")
                else {
                    continue;
                };
                let headers = std::str::from_utf8(&request[..header_end]).unwrap();
                let request_line = headers.lines().next().expect("HTTP request line");
                let content_length = headers.lines().skip(1).find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case("content-length")
                        .then(|| value.trim().parse::<usize>().expect("valid content length"))
                });
                let body_bytes = if request_line.starts_with("POST ") {
                    content_length.expect("POST request has a content length")
                } else {
                    content_length.unwrap_or(0)
                };
                if request.len() >= header_end + 4 + body_bytes {
                    break;
                }
            }
            write!(
                stream,
                "HTTP/1.1 {status} Synthetic\r\nContent-Type: application/json\r\nContent-Length: {declared_body_bytes}\r\nConnection: close\r\n\r\n{body}"
            )
            .unwrap();
        });
        (
            Endpoint {
                base: format!("http://{address}"),
                token: "tbc_test".to_owned(),
                origin: Origin::Provisioned,
            },
            server,
        )
    }

    #[test]
    fn the_third_outcome_renders_named_and_keeps_the_other_two_intact() {
        // 202 + decisionPending: not a result, not an error. Without its own
        // branch it falls through to an absent "result" and becomes Ok(None) --
        // a silent exit 0 telling an agent the action happened.
        let pending = parse_response(
            202,
            r#"{"decisionPending":{"decisionRequestId":"dr_7","code":"decision_pending","message":"this action needs an owner decision; request dr_7 is open"}}"#,
        )
        .unwrap_err();
        let (human, machine) = readings(&pending);
        assert_eq!(
            human,
            "decision_pending: this action needs an owner decision; request dr_7 is open (dr_7)"
        );
        assert_eq!(
            machine,
            serde_json::json!({
                "ok": false,
                "httpStatus": 202,
                "decisionPending": {
                    "decisionRequestId": "dr_7",
                    "code": "decision_pending",
                    "message": "this action needs an owner decision; request dr_7 is open"
                }
            })
        );
        assert!(machine.get("error").is_none(), "{machine}");

        // A malformed pending envelope still names itself rather than vanishing.
        let (human, _machine) =
            readings(&parse_response(202, r#"{"decisionPending":{}}"#).unwrap_err());
        assert_eq!(
            human,
            "decision_pending: this action needs an owner decision (undefined)"
        );

        // Its copy gets the same masking as an error envelope's.
        let (_human, machine) = readings(
            &parse_response(202, r#"{"decisionPending":{"authToken":"tbc_leaked"}}"#).unwrap_err(),
        );
        assert_eq!(
            machine["decisionPending"]["authToken"],
            "[REDACTED:secret_field]"
        );

        // The two shapes that already worked are untouched.
        assert_eq!(
            parse_response(200, r#"{"result":{"id":"asg_1"}}"#),
            Ok(Some(serde_json::json!({"id": "asg_1"})))
        );
        let (human, _machine) = readings(
            &parse_response(403, r#"{"error":{"code":"denied","message":"no"}}"#).unwrap_err(),
        );
        assert_eq!(human, "denied: no");
        let (human, _machine) = readings(
            &parse_response(
                500,
                r#"{"error":{"code":"decision_request_integrity_invalid","message":"decision request integrity check failed","requestId":"dr_exact"}}"#,
            )
            .unwrap_err(),
        );
        assert_eq!(
            human,
            "decision_request_integrity_invalid: decision request integrity check failed (dr_exact)"
        );
    }

    #[test]
    fn successful_error_envelopes_are_visible_failures() {
        let (human, machine) = readings(
            &parse_response(200, r#"{"error":{"code":"denied","message":"no"}}"#).unwrap_err(),
        );
        assert_eq!(human, "denied: no");
        assert_eq!(
            machine,
            serde_json::json!({
                "ok": false,
                "httpStatus": 200,
                "error": {"code": "denied", "message": "no"}
            })
        );
    }

    #[test]
    fn observe_other_validity_refusal_names_the_limit_for_cli_users() {
        let (human, machine) = readings(
            &parse_response(
                400,
                r#"{"error":{"code":"invalid_other_evidence","message":"invalid --valid-until: must be no more than 15 minutes after --observed-at (defaults to server acceptance time)"}}"#,
            )
            .unwrap_err(),
        );

        assert_eq!(
            human,
            "invalid_other_evidence: invalid --valid-until: must be no more than 15 minutes after --observed-at (defaults to server acceptance time)"
        );
        assert_eq!(
            machine["error"]["message"],
            "invalid --valid-until: must be no more than 15 minutes after --observed-at (defaults to server acceptance time)"
        );
    }

    #[test]
    fn a_refusal_keeps_its_status_and_every_field_of_the_error_envelope() {
        let body = serde_json::json!({
            "error": {
                "code": "adapter_unavailable",
                "message": "adapter for codex/luna on host node-b is degraded",
                "requestId": "req_9",
                "diagnostic": {
                    "kind": "circuit_open",
                    "origin": "adapter_coordinator",
                    "consecutiveFailures": 3,
                    "cause": {"kind": "exit", "reason": "boom", "generation": 4},
                    "unknownUpstreamField": {"nested": [1, 2]}
                },
                "foreignField": true
            }
        });
        let error = parse_response(503, &body.to_string()).unwrap_err();
        let (human, machine) = readings(&error);

        assert_eq!(
            human,
            "adapter_unavailable: adapter for codex/luna on host node-b is degraded (req_9)"
        );
        assert_eq!(machine["httpStatus"], 503);
        assert_eq!(machine["ok"], false);
        assert_eq!(machine["error"], body["error"]);
    }

    #[test]
    fn a_refusal_without_a_code_says_so_instead_of_inventing_one() {
        let (human, machine) =
            readings(&parse_response(500, r#"{"error":{"message":"it broke"}}"#).unwrap_err());
        assert_eq!(human, "HTTP 500 error without a code: it broke");
        assert!(!human.contains("undefined"), "{human}");
        assert_eq!(machine["error"], serde_json::json!({"message": "it broke"}));

        let (human, machine) = readings(&parse_response(502, r#"{"detail":"bad"}"#).unwrap_err());
        assert_eq!(
            human,
            r#"gateway answered HTTP 502 without an error object: {"detail":"bad"}"#
        );
        assert_eq!(
            machine,
            serde_json::json!({"ok": false, "httpStatus": 502, "body": {"detail": "bad"}})
        );
    }

    #[test]
    fn an_undecodable_reply_is_its_own_failure_and_keeps_what_arrived() {
        let body = "<html>502 Bad Gateway token=sk-fixture-SENTINEL-0123456789abcdef</html>";
        let error = parse_response(502, body).unwrap_err();
        let (human, machine) = readings(&error);

        assert!(
            human.starts_with("gateway reply (HTTP 502) is not JSON: expected value"),
            "{human}"
        );
        assert!(human.contains("<html>502 Bad Gateway"), "{human}");
        assert!(!error.contains("SENTINEL"), "{error}");
        assert_eq!(machine["httpStatus"], 502);
        assert_eq!(machine["error"]["code"], "response_undecodable");
        assert_eq!(machine["error"]["line"], 1);
        assert_eq!(machine["error"]["column"], 1);
        assert_eq!(machine["error"]["bodyBytes"], body.len());
        assert_eq!(
            machine["error"]["body"],
            // A bare value is masked to the next delimiter, as the gateway masks it.
            "<html>502 Bad Gateway token=[REDACTED:secret_field]"
        );

        // A reply cut off mid-body names where decoding stopped.
        let (_human, machine) =
            readings(&parse_response(200, r#"{"result":{"id":"asg_"#).unwrap_err());
        assert_eq!(machine["httpStatus"], 200);
        assert_eq!(machine["error"]["code"], "response_undecodable");
        assert_eq!(machine["error"]["body"], r#"{"result":{"id":"asg_"#);
        assert!(
            machine["error"]["message"]
                .as_str()
                .unwrap()
                .contains("EOF"),
            "{machine}"
        );
    }

    #[test]
    fn an_undecodable_reply_masks_unterminated_quoted_secrets_on_both_channels() {
        let bodies = [
            (
                "{\"password\":\"fixtureSENTINEL",
                "{\"password\":\"[REDACTED:secret_field]\"",
            ),
            (
                "api-key: 'fixtureSENTINEL",
                "api-key: '[REDACTED:secret_field]'",
            ),
            (
                "{\"password\":\"fixtureSENTINEL\\",
                "{\"password\":\"[REDACTED:secret_field]\"",
            ),
            (
                "api-key: 'fixtureSENTINEL\\",
                "api-key: '[REDACTED:secret_field]'",
            ),
            (
                "api-key: 'prefix\\'fixtureSENTINEL'",
                "api-key: '[REDACTED:secret_field]'",
            ),
            (
                "api-key: 'prefix\\'tailSENTINEL",
                "api-key: '[REDACTED:secret_field]'",
            ),
        ];

        for (body, expected) in bodies {
            let error = parse_response(502, body).unwrap_err();
            let (human, machine) = readings(&error);

            assert!(!human.contains("fixtureSENTINEL"), "{human}");
            assert!(human.contains("[REDACTED:secret_field]"), "{human}");
            assert!(!human.contains("tailSENTINEL"), "{human}");
            assert_eq!(machine["error"]["body"], expected);
            assert!(
                !machine.to_string().contains("fixtureSENTINEL"),
                "{machine}"
            );
            assert!(!machine.to_string().contains("tailSENTINEL"), "{machine}");
        }
    }

    #[test]
    fn an_undecodable_copy_is_bounded_on_a_character_boundary() {
        let body = format!("{}é{}", "x".repeat(BODY_LIMIT - 1), "y".repeat(100));
        let copy = bounded_body(&body);
        assert_eq!(
            copy,
            format!("{}...[truncated]", "x".repeat(BODY_LIMIT - 1))
        );

        assert_eq!(
            redact_body("Authorization: Bearer abcdefghijklmnop rest ghp_short"),
            "Authorization: Bearer [REDACTED:secret_field] rest ghp_short"
        );
        assert_eq!(
            redact_body("sent Bearer abcdefghijklmnop rest"),
            "sent Bearer [REDACTED:token] rest"
        );
        assert_eq!(redact_body("mask-sk-abcdefgh"), "mask-[REDACTED:token]");
        assert_eq!(redact_body("task_abcdefghij"), "task_abcdefghij");
    }

    // Each form `Tightbeam.ErrorDiagnostic.redact_text/1` masks, with the same marker
    // and the text around it kept.
    #[test]
    fn a_body_loses_the_secret_forms_the_gateway_masks() {
        let cases = [
            (
                "login failed: password=fixtureSENTINEL, retry later",
                "login failed: password=[REDACTED:secret_field], retry later",
            ),
            (
                "primary DB failure password=[REDACTED:secret_field]",
                "primary DB failure password=[REDACTED:secret_field]",
            ),
            (
                r#"{"detail": "x", "client_secret": "fixture\"SENTINEL"}"#,
                r#"{"detail": "x", "client_secret": "[REDACTED:secret_field]"}"#,
            ),
            (
                "api-key: 'fixtureSENTINEL' kept",
                "api-key: '[REDACTED:secret_field]' kept",
            ),
            (
                "{\"password\":\"fixtureSENTINEL",
                "{\"password\":\"[REDACTED:secret_field]\"",
            ),
            (
                "api-key: 'fixtureSENTINEL",
                "api-key: '[REDACTED:secret_field]'",
            ),
            (
                "{\"password\":\"fixtureSENTINEL\\",
                "{\"password\":\"[REDACTED:secret_field]\"",
            ),
            (
                "api-key: 'fixtureSENTINEL\\",
                "api-key: '[REDACTED:secret_field]'",
            ),
            (
                "%{\"password\" => \"fixtureSENTINEL\", status: 401}",
                "%{\"password\" => \"[REDACTED:secret_field]\", status: 401}",
            ),
            (
                "Authorization: Basic Zml4dHVyZVNFTlRJTkVM\nHost: db.test",
                "Authorization: Basic [REDACTED:secret_field]\nHost: db.test",
            ),
            (
                "Cookie: session=fixtureSENTINEL; theme=dark",
                "Cookie: [REDACTED:secret_field]; theme=dark",
            ),
            (
                "fetch https://svc:fixtureSENTINEL@db.test/x failed",
                "fetch https://[REDACTED:userinfo]@db.test/x failed",
            ),
            (
                "clone git+ssh://fixtureSENTINEL@host/repo",
                "clone git+ssh://[REDACTED:userinfo]@host/repo",
            ),
            (
                "key -----BEGIN RSA PRIVATE KEY-----\nfixtureSENTINEL\n-----END RSA PRIVATE KEY----- end",
                "key [REDACTED:private_key] end",
            ),
            (
                "cut -----BEGIN PRIVATE KEY-----\nfixtureSENTINEL",
                "cut [REDACTED:private_key]",
            ),
            (
                "PASSWORD = fixtureSENTINEL",
                "PASSWORD = [REDACTED:secret_field]",
            ),
            (
                "github_token=fine mytoken=fine",
                "github_token=fine mytoken=fine",
            ),
            (
                "-----BEGIN CERTIFICATE----- ok",
                "-----BEGIN CERTIFICATE----- ok",
            ),
            ("see https://db.test/a@b", "see https://db.test/a@b"),
            (
                "café password=fixtureSENTINEL é",
                "café password=[REDACTED:secret_field] é",
            ),
        ];
        for (body, expected) in cases {
            let redacted = redact_body(body);
            assert_eq!(redacted, expected, "{body}");
            assert_eq!(redact_body(&redacted), expected, "redacting {body} twice");
        }
    }

    #[test]
    fn a_transport_failure_keeps_safe_context_on_both_error_channels() {
        let rendered = transport_failure_parts(
            "ConnectionFailed",
            "connect failed for https://user:fixtureSENTINEL@host.test: token=fixtureSENTINEL",
        );
        let (human, machine) = readings(&rendered);

        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(
            human.contains("https://[REDACTED:userinfo]@host.test"),
            "{human}"
        );
        assert!(human.contains("token=[REDACTED:secret_field]"), "{human}");
        assert_eq!(machine["error"]["code"], "transport_failed");
        assert_eq!(
            machine["error"]["message"],
            "connect failed for https://[REDACTED:userinfo]@host.test: token=[REDACTED:secret_field]"
        );
    }

    // A decoded reply keeps every field; only a secret-named field's value and secret
    // text inside strings are replaced, and a cut names what it left out.
    #[test]
    fn a_decoded_refusal_keeps_its_fields_and_loses_its_secrets() {
        let body = serde_json::json!({
            "error": {
                "code": "upstream_refused",
                "message": "auth failed: password=fixtureSENTINEL",
                "requestId": "req_1",
                "apiKey": "fixtureSENTINEL",
                "sessionToken": null,
                "diagnostic": {
                    "kind": "upstream",
                    "headers": {"Set-Cookie": "sid=fixtureSENTINEL", "x-trace": "t1"},
                    "url": "https://svc:fixtureSENTINEL@db.test/x"
                },
                "unknownField": [1, 2]
            }
        });
        let error = parse_response(502, &body.to_string()).unwrap_err();
        assert!(!error.contains("SENTINEL"), "{error}");
        let (human, machine) = readings(&error);
        assert_eq!(
            human,
            "upstream_refused: auth failed: password=[REDACTED:secret_field] (req_1)"
        );
        assert_eq!(
            machine["error"],
            serde_json::json!({
                "code": "upstream_refused",
                "message": "auth failed: password=[REDACTED:secret_field]",
                "requestId": "req_1",
                "apiKey": "[REDACTED:secret_field]",
                "sessionToken": null,
                "diagnostic": {
                    "kind": "upstream",
                    "headers": {"Set-Cookie": "[REDACTED:secret_field]", "x-trace": "t1"},
                    "url": "https://[REDACTED:userinfo]@db.test/x"
                },
                "unknownField": [1, 2]
            })
        );

        let body = serde_json::json!({
            "detail": "denied",
            "token": "fixtureSENTINEL",
            "items": (0..101).collect::<Vec<_>>(),
            "trace": "x".repeat(STRING_LIMIT + 1)
        });
        let error = parse_response(403, &body.to_string()).unwrap_err();
        assert!(!error.contains("SENTINEL"), "{error}");
        let (human, machine) = readings(&error);
        assert!(human.starts_with("gateway answered HTTP 403 without an error object: "));
        assert!(human.ends_with("...[truncated]"), "{human}");
        let kept = &machine["body"];
        assert_eq!(kept["detail"], "denied");
        assert_eq!(kept["token"], "[REDACTED:secret_field]");
        assert_eq!(kept["items"].as_array().unwrap().len(), LIST_LIMIT + 1);
        assert_eq!(
            kept["items"][LIST_LIMIT],
            serde_json::json!({"$type": "omitted", "reason": "list_limit", "count": 1})
        );
        assert_eq!(kept["trace"]["$type"], "truncated_string");
        assert_eq!(kept["trace"]["bytes"], STRING_LIMIT + 1);
        assert_eq!(kept["trace"]["prefix"], "x".repeat(STRING_LIMIT));

        let refusal: Value = serde_json::from_str(&tune_refusal_json(
            409,
            r#"{"error":{"code":"busy","secret":"fixtureSENTINEL"}}"#,
        ))
        .unwrap();
        assert_eq!(
            refusal,
            serde_json::json!({
                "ok": false,
                "httpStatus": 409,
                "code": "busy",
                "secret": "[REDACTED:secret_field]"
            })
        );
    }

    #[test]
    fn typed_attempt_projection_keeps_cli_and_gateway_facts_distinct() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::dns_failure();
        let body = serde_json::json!({
            "error": {
                "code": "adapter_unavailable",
                "message": "failed with Authorization: Bearer fixtureSENTINEL",
                "requestId": "req_foreign",
                "diagnostic": {"origin": "adapter_coordinator", "phase": "checkout"},
                "unknown": {"kept": true}
            }
        });
        let rendered = parse_response_with_attempt(503, &body.to_string(), Some(fixture.render()))
            .unwrap_err();
        let (human, machine) = readings(&rendered);

        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(human.contains("attempt requestId=req_abcdefghijklmnopqrstuv operation=cli.list"));
        assert!(human.contains("diagnostic code=gateway_unavailable operation=cli.list"));
        assert!(human.contains("cause=dns_failed elapsedMs=12 timeoutSource=none budgetMs=null"));
        assert!(
            human.contains(
                "gatewayAccepted=false effectKind=read effectState=none action=retry_safe"
            )
        );
        assert_eq!(
            machine["attempt"],
            serde_json::json!({
                "requestId": "req_abcdefghijklmnopqrstuv",
                "operation": "cli.list",
                "listenerGeneration": null,
                "diagnostic": {
                    "code": "gateway_unavailable",
                    "operation": "cli.list",
                    "cause": "dns_failed",
                    "elapsedMs": 12,
                    "timeoutSource": "none",
                    "budgetMs": null,
                    "gatewayAccepted": false,
                    "effectKind": "read",
                    "effectState": "none",
                    "action": "retry_safe"
                },
                "receipt": "recorded"
            })
        );
        assert_eq!(
            machine["error"]["message"],
            "failed with Authorization: Bearer [REDACTED:secret_field]"
        );
        assert!(
            !rendered.contains("[REDACTED:secret_field]]"),
            "redaction markers must not be rewritten: {rendered}"
        );
        assert_eq!(machine["error"]["requestId"], "req_foreign");
        assert_eq!(
            machine["error"]["diagnostic"]["origin"],
            "adapter_coordinator"
        );
        assert_eq!(machine["error"]["diagnostic"]["phase"], "checkout");
        assert_eq!(machine["error"]["unknown"]["kept"], true);
    }

    #[test]
    fn decision_pending_with_attempt_redacts_before_rendering_and_keeps_both_objects() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::unclassified();
        let rendered = parse_response_with_attempt(
            202,
            r#"{"decisionPending":{"decisionRequestId":"dr_7","code":"decision_pending","message":"owner reply token=fixtureSENTINEL","authToken":"fixtureSENTINEL"}}"#,
            Some(fixture.render()),
        )
        .unwrap_err();
        let (human, machine) = readings(&rendered);

        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(
            human.starts_with("decision_pending: owner reply token=[REDACTED:secret_field] (dr_7)"),
            "{human}"
        );
        assert!(human.contains("diagnostic=unknown"), "{human}");
        assert_eq!(
            machine["decisionPending"],
            serde_json::json!({
                "decisionRequestId": "dr_7",
                "code": "decision_pending",
                "message": "owner reply token=[REDACTED:secret_field]",
                "authToken": "[REDACTED:secret_field]"
            })
        );
        assert_eq!(
            machine["attempt"],
            serde_json::json!({
                "requestId": "req_abcdefghijklmnopqrstuv",
                "operation": "cli.tune",
                "listenerGeneration": null,
                "diagnostic": null,
                "receipt": "unavailable"
            })
        );
    }

    #[test]
    fn db_timeout_keeps_its_db_operation_and_report_request_id() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::db_timeout();
        let rendered = parse_response_with_attempt(
            503,
            r#"{"error":{"code":"db_timeout","message":"database operation timed out","requestId":"req_abcdefghijklmnopqrstuv","diagnostic":{"operation":"db.transaction","timeoutSource":"otp_db_call"}}}"#,
            Some(fixture.render()),
        )
        .unwrap_err();
        let (human, machine) = readings(&rendered);

        assert!(human.contains("operation=db.transaction cause=db_caller_timeout elapsedMs=5037"));
        assert!(human.contains("timeoutSource=otp_db_call budgetMs=5000"));
        assert!(human.contains("do not retry; report request ID req_abcdefghijklmnopqrstuv"));
        assert_eq!(machine["attempt"]["operation"], "cli.add_user");
        assert_eq!(
            machine["attempt"]["diagnostic"]["operation"],
            "db.transaction"
        );
        assert_eq!(machine["attempt"]["diagnostic"]["elapsedMs"], 5037);
        assert_eq!(machine["attempt"]["diagnostic"]["budgetMs"], 5000);
        assert_eq!(
            machine["attempt"]["diagnostic"]["action"],
            "do_not_retry_report"
        );
        assert_eq!(machine["attempt"]["receipt"], "not_applicable");
        assert_eq!(
            machine["error"]["diagnostic"]["operation"],
            "db.transaction"
        );
    }

    #[test]
    fn tune_attempt_collision_preserves_the_sanitized_upstream_object() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::uncertain_write();
        let rendered = tune_refusal_json_with_attempt(
            409,
            r#"{"error":{"code":"refused","message":"password=fixtureSENTINEL","attempt":{"upstream":true},"upstreamError":{"prior":"kept"}}}"#,
            Some(fixture.render()),
        );
        let refusal: Value = serde_json::from_str(&rendered).unwrap();

        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(
            !rendered.contains('\n'),
            "tune stays one JSON line: {rendered}"
        );
        assert_eq!(refusal["attempt"]["operation"], "cli.add_user");
        assert_eq!(refusal["attempt"]["diagnostic"]["cause"], Value::Null);
        assert_eq!(
            refusal["attempt"]["diagnostic"]["gatewayAccepted"],
            "unknown"
        );
        assert_eq!(refusal["attempt"]["receipt"], "unavailable");
        assert_eq!(
            refusal["upstreamError"],
            serde_json::json!({
                "code": "refused",
                "message": "password=[REDACTED:secret_field]",
                "attempt": {"upstream": true},
                "upstreamError": {"prior": "kept"}
            })
        );
        assert_eq!(refusal["ok"], false);
        assert_eq!(refusal["httpStatus"], 409);
    }

    #[test]
    fn receipt_sink_failure_cause_reaches_the_human_line_only() {
        use crate::attempt_diagnostic::ReceiptFailure;
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::uncertain_write().with_receipt(
            ReceiptAvailability::Unavailable(Some(ReceiptFailure {
                step: "create_dir",
                kind: Some(std::io::ErrorKind::PermissionDenied),
            })),
        );
        let read_error = std::io::Error::new(std::io::ErrorKind::Other, "read failed");
        let rendered = unreadable_response_with_attempt(
            503,
            &read_error,
            Some(fixture.render()),
            FailurePresentation::Ordinary,
        );
        let (human, machine) = readings(&rendered);
        assert!(
            human.contains(
                "diagnosticReceipt=unavailable cause=create_dir errorKind=PermissionDenied"
            ),
            "{human}"
        );
        assert_eq!(machine["attempt"]["receipt"], "unavailable");
        assert!(!machine.to_string().contains("create_dir"), "{machine}");
    }

    #[test]
    fn read_and_decode_failures_keep_attempt_receipt_and_redact_synthetic_secrets() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::uncertain_write();
        let read_error = std::io::Error::new(
            std::io::ErrorKind::Other,
            "read failed: token=tbc_fixtureSENTINEL",
        );
        let rendered = unreadable_response_with_attempt(
            503,
            &read_error,
            Some(fixture.render()),
            FailurePresentation::Ordinary,
        );
        let (human, machine) = readings(&rendered);
        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(human.contains("diagnosticReceipt=unavailable"), "{human}");
        assert_eq!(machine["error"]["code"], "response_unreadable");
        assert_eq!(
            machine["error"]["message"],
            "read failed: token=[REDACTED:secret_field]"
        );
        assert_eq!(machine["attempt"]["receipt"], "unavailable");
        assert!(
            !rendered.contains("[REDACTED:secret_field]]"),
            "redaction markers must not be rewritten: {rendered}"
        );

        let rendered = unreadable_response(503, &read_error);
        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        let (human, machine) = readings(&rendered);
        assert!(human.contains("token=[REDACTED:secret_field]"), "{human}");
        assert_eq!(
            machine["error"]["message"],
            "read failed: token=[REDACTED:secret_field]"
        );

        let invalid_body = "not json; Authorization: Bearer fixtureSENTINEL";
        let decode_error = serde_json::from_str::<Value>(invalid_body).unwrap_err();
        let rendered = undecodable_response_with_attempt(
            502,
            invalid_body,
            &decode_error,
            Some(fixture.render()),
            FailurePresentation::Tune,
        );
        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(
            !rendered.contains('\n'),
            "tune stays one JSON line: {rendered}"
        );
        let refusal: Value = serde_json::from_str(&rendered).unwrap();
        assert_eq!(refusal["code"], "response_undecodable");
        assert_eq!(
            refusal["body"],
            "not json; Authorization: Bearer [REDACTED:secret_field]"
        );
        assert_eq!(refusal["attempt"]["receipt"], "unavailable");

        let unterminated_body = "not json; api-key: 'fixtureSENTINEL";
        let decode_error = serde_json::from_str::<Value>(unterminated_body).unwrap_err();
        let expected_body = "not json; api-key: '[REDACTED:secret_field]'";

        let rendered = undecodable_response_with_attempt(
            502,
            unterminated_body,
            &decode_error,
            Some(fixture.render()),
            FailurePresentation::Ordinary,
        );
        let (human, machine) = readings(&rendered);
        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(human.contains(expected_body), "{human}");
        assert_eq!(machine["error"]["body"], expected_body);
        assert_eq!(machine["attempt"]["receipt"], "unavailable");

        let rendered = undecodable_response_with_attempt(
            502,
            unterminated_body,
            &decode_error,
            Some(fixture.render()),
            FailurePresentation::Tune,
        );
        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        assert!(
            !rendered.contains('\n'),
            "tune stays one JSON line: {rendered}"
        );
        let refusal: Value = serde_json::from_str(&rendered).unwrap();
        assert_eq!(refusal["body"], expected_body);
        assert_eq!(refusal["attempt"]["receipt"], "unavailable");

        let escaped_eof_body = "not json; api-key: 'prefix\\'tailSENTINEL";
        let decode_error = serde_json::from_str::<Value>(escaped_eof_body).unwrap_err();
        let expected_escaped_eof_body = "not json; api-key: '[REDACTED:secret_field]'";

        let rendered = undecodable_response_with_attempt(
            502,
            escaped_eof_body,
            &decode_error,
            Some(fixture.render()),
            FailurePresentation::Ordinary,
        );
        let (human, machine) = readings(&rendered);
        assert!(!rendered.contains("tailSENTINEL"), "{rendered}");
        assert!(human.contains(expected_escaped_eof_body), "{human}");
        assert_eq!(machine["error"]["body"], expected_escaped_eof_body);
        assert_eq!(machine["attempt"]["receipt"], "unavailable");

        let rendered = undecodable_response_with_attempt(
            502,
            escaped_eof_body,
            &decode_error,
            Some(fixture.render()),
            FailurePresentation::Tune,
        );
        assert!(!rendered.contains("tailSENTINEL"), "{rendered}");
        assert!(
            !rendered.contains('\n'),
            "tune stays one JSON line: {rendered}"
        );
        let refusal: Value = serde_json::from_str(&rendered).unwrap();
        assert_eq!(refusal["body"], expected_escaped_eof_body);
        assert_eq!(refusal["attempt"]["receipt"], "unavailable");
    }

    #[test]
    fn absent_attempt_keeps_the_existing_parser_and_tune_projection() {
        let body = r#"{"error":{"code":"denied","message":"no"}}"#;
        assert_eq!(
            parse_response_with_attempt(403, body, None),
            parse_response(403, body)
        );
        assert_eq!(
            tune_refusal_json_with_attempt(409, body, None),
            tune_refusal_json(409, body)
        );
    }

    #[test]
    fn unknown_attempt_evidence_stays_null_and_says_receipt_unavailable() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::unclassified();
        let rendered = parse_response_with_attempt(
            500,
            r#"{"error":{"code":"denied","requestId":"req_foreign"}}"#,
            Some(fixture.render()),
        )
        .unwrap_err();
        let (human, machine) = readings(&rendered);

        assert!(human.contains("diagnostic=unknown"), "{human}");
        assert!(human.contains("diagnosticReceipt=unavailable"), "{human}");
        assert_eq!(
            machine["attempt"],
            serde_json::json!({
                "requestId": "req_abcdefghijklmnopqrstuv",
                "operation": "cli.tune",
                "listenerGeneration": null,
                "diagnostic": null,
                "receipt": "unavailable"
            })
        );
        assert_eq!(machine["error"]["requestId"], "req_foreign");
    }

    #[test]
    fn non_dispatch_status_failure_keeps_foreign_fields_and_local_attempt_separate() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let fixture = AttemptFixture::unclassified();
        let rendered = status_failure_with_attempt(
            502,
            r#"{"error":{"code":"proxy_refused","requestId":"req_foreign","diagnostic":{"cause":"proxy"},"detail":"kept"}}"#,
            Some(fixture.render()),
        );
        let (human, machine) = readings(&rendered);

        assert!(human.starts_with("proxy_refused"), "{human}");
        assert_eq!(machine["error"]["requestId"], "req_foreign");
        assert_eq!(machine["error"]["diagnostic"]["cause"], "proxy");
        assert_eq!(machine["error"]["detail"], "kept");
        assert_eq!(
            machine["attempt"]["requestId"],
            "req_abcdefghijklmnopqrstuv"
        );
        assert_eq!(machine["attempt"]["diagnostic"], Value::Null);
    }

    #[test]
    fn transport_failure_renders_attempt_action_and_keeps_receipt_unavailable_visible() {
        use crate::attempt_diagnostic::test_fixtures::Attempt as AttemptFixture;

        let ureq::Error::Transport(error) = ureq::get("http://127.0.0.1:1").call().unwrap_err()
        else {
            panic!("port 1 should fail before an HTTP response");
        };
        let fixture = AttemptFixture::uncertain_write();
        let rendered = transport_failure_with_attempt(
            &error,
            Some(fixture.render()),
            FailurePresentation::Ordinary,
        );
        let (human, machine) = readings(&rendered);

        assert!(
            human.contains("action=retry_same_idempotency_key"),
            "{human}"
        );
        assert!(
            human.contains("retry only with the same idempotency key"),
            "{human}"
        );
        assert!(human.contains("diagnosticReceipt=unavailable"), "{human}");
        assert_eq!(machine["error"]["code"], "transport_failed");
        assert_eq!(machine["attempt"]["diagnostic"]["cause"], Value::Null);
        assert_eq!(
            machine["attempt"]["diagnostic"]["gatewayAccepted"],
            "unknown"
        );
    }

    #[test]
    fn session_wake_response_preserves_the_gateway_refusal_code_and_message() {
        let refusal = parse_session_response(
            403,
            r#"{"error":{"code":"identity_not_yours","message":"selected session is not yours"}}"#,
        )
        .unwrap_err();

        match refusal {
            SessionSendError::Response { code, message } => {
                assert_eq!(code, "identity_not_yours");
                assert_eq!(message, "selected session is not yours");
            }
            _ => panic!("expected structured gateway refusal"),
        }
    }

    #[test]
    fn an_unreachable_gateway_is_a_transport_failure_without_a_status() {
        let endpoint = Endpoint {
            base: "http://127.0.0.1:1".to_owned(),
            token: "tbc_test".to_owned(),
            origin: Origin::Provisioned,
        };
        let request = RequestSpec {
            attempt_context: None,
            receipt_base_override: None,
            path: "/dispatch",
            body_json: r#"{"verb":"list","params":{}}"#.to_owned(),
        };
        let error = send_to(&endpoint, &request).unwrap_err();
        let (human, machine) = readings(&error);

        assert!(!human.is_empty());
        assert_eq!(machine["error"]["code"], "transport_failed");
        assert_eq!(machine["error"]["kind"], "ConnectionFailed");
        assert!(machine.get("httpStatus").is_none(), "{machine}");

        let tune_request = RequestSpec {
            attempt_context: None,
            receipt_base_override: None,
            path: "/dispatch",
            body_json: r#"{"verb":"tune","params":{}}"#.to_owned(),
        };
        let tune_error = send_to(&endpoint, &tune_request).unwrap_err();
        assert!(
            !tune_error.contains('\n'),
            "Tune is one JSON line: {tune_error}"
        );
        let tune: Value = serde_json::from_str(&tune_error).unwrap();
        assert_eq!(tune["ok"], false);
        assert_eq!(tune["code"], "transport_failed");
        assert_eq!(tune["kind"], "ConnectionFailed");
        assert!(tune.get("httpStatus").is_none(), "{tune}");
    }

    #[test]
    fn no_attempt_unreadable_callers_preserve_ordinary_and_tune_shapes() {
        let partial = "Authorization: Bearer fixtureSENTINEL";
        for (body_json, tune) in [
            (r#"{"verb":"list","params":{}}"#, false),
            (r#"{"verb":"tune","params":{}}"#, true),
        ] {
            let (endpoint, server) = local_response(503, partial, partial.len() + 20);
            let request = RequestSpec {
                attempt_context: None,
                receipt_base_override: None,
                path: "/dispatch",
                body_json: body_json.to_owned(),
            };

            let rendered = send_to(&endpoint, &request).unwrap_err();
            server.join().unwrap();

            assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
            if tune {
                assert!(
                    !rendered.contains('\n'),
                    "Tune is one JSON line: {rendered}"
                );
                let machine: Value = serde_json::from_str(&rendered).unwrap();
                assert_eq!(machine["ok"], false);
                assert_eq!(machine["httpStatus"], 503, "machine output: {machine:?}");
                assert_eq!(machine["code"], "response_unreadable");
                assert!(!machine["message"].as_str().unwrap().is_empty());
            } else {
                let (human, machine) = readings(&rendered);
                assert!(!human.is_empty());
                assert_eq!(machine["ok"], false);
                assert_eq!(machine["httpStatus"], 503, "machine output: {machine:?}");
                assert_eq!(machine["error"]["code"], "response_unreadable");
                assert!(!machine["error"]["message"].as_str().unwrap().is_empty());
            }
        }
    }

    #[test]
    fn no_attempt_version_decode_keeps_status_location_and_redacted_body() {
        let encoded = "not JSON; Authorization: Bearer fixtureSENTINEL";
        let (endpoint, server) = local_response(200, encoded, encoded.len());
        let request = RequestSpec {
            attempt_context: None,
            receipt_base_override: None,
            path: "/version",
            body_json: "{}".to_owned(),
        };

        let rendered = send_to(&endpoint, &request).unwrap_err();
        server.join().unwrap();

        assert!(!rendered.contains("fixtureSENTINEL"), "{rendered}");
        let (human, machine) = readings(&rendered);
        assert!(human.contains("HTTP 200"), "{human}");
        assert_eq!(machine["ok"], false);
        assert_eq!(machine["httpStatus"], 200);
        assert_eq!(machine["error"]["code"], "response_undecodable");
        assert!(machine["error"]["line"].as_u64().is_some());
        assert!(machine["error"]["column"].as_u64().is_some());
        assert_eq!(machine["error"]["bodyBytes"], encoded.len());
        assert_eq!(
            machine["error"]["body"],
            "not JSON; Authorization: Bearer [REDACTED:secret_field]"
        );
    }

    #[test]
    fn only_the_tune_verb_routes_to_the_tune_refusal_shape() {
        let tune = RequestSpec {
            attempt_context: None,
            receipt_base_override: None,
            path: "/dispatch",
            body_json: r#"{"verb":"tune","params":{}}"#.to_owned(),
        };
        let mention = RequestSpec {
            attempt_context: None,
            receipt_base_override: None,
            path: "/dispatch",
            body_json: r#"{"verb":"wake","params":{"prompt":"{\"verb\":\"tune\"}"}}"#.to_owned(),
        };
        assert!(is_tune(&tune));
        assert!(mention.body_json.contains(r#"verb\":\"tune"#));
        assert!(!is_tune(&mention));
    }

    #[test]
    fn provisioning_distinguishes_a_satellite_from_the_gateway_host_and_from_staleness() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("tightbeam_cli_provisioned_{unique}"));
        let cases = [
            (
                "satellite",
                r#"{"url":"http://gw:11373","cliToken":"t","machine":"work-1"}"#,
                Provisioned::Satellite {
                    machine: Some("work-1".to_owned()),
                },
            ),
            (
                "stale_satellite",
                r#"{"url":"http://gw:11373","cliToken":"t"}"#,
                Provisioned::Satellite { machine: None },
            ),
            (
                "gateway_host",
                r#"{"port":11373,"cliToken":"t"}"#,
                Provisioned::GatewayHost,
            ),
        ];
        for (name, body, expected) in cases {
            let dir = root.join(name);
            fs::create_dir_all(&dir).unwrap();
            fs::write(dir.join("gateway.json"), body).unwrap();
            assert_eq!(provisioned_in(&dir), expected, "{name}");
        }
        assert_eq!(
            provisioned_in(&root.join("nothing-here")),
            Provisioned::Absent
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn breathing_serializes_typed_non_session_target_params() {
        assert_eq!(
            body(&["breathing", "assignment", "asg_1", "--as-user", "carla"]),
            r#"{"asUser":"carla","verb":"breathing","params":{"targetKind":"assignment","targetId":"asg_1"}}"#
        );
    }
}

#[cfg(test)]
mod session_diagnose_tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    struct FixtureIo {
        request_headers_complete: bool,
        declared_request_body_bytes: usize,
        request_body_bytes_read: usize,
        response_bytes_to_write: usize,
        response_bytes_written: usize,
    }

    fn command(args: &[&str]) -> Result<Command, String> {
        crate::args::parse(args.iter().map(|s| s.to_string()).collect())
    }

    #[test]
    fn exact_user_target_builds_dedicated_read_only_request() {
        let parsed = command(&[
            "session-diagnose",
            "--session",
            "seat",
            "--as-user",
            "nora",
            "--json",
        ])
        .unwrap();
        let request = build_request(&parsed).unwrap();
        assert_eq!(request.path, "/agent/session-diagnose");
        assert!(request.attempt_context.is_none());
        assert!(request.receipt_base_override.is_none());
        assert_eq!(
            serde_json::from_str::<Value>(&request.body_json).unwrap(),
            serde_json::json!({"asUser":"nora", "sessionKey":"seat"})
        );
        for (flag, field) in [("--as", "as"), ("--as-process", "asProcess")] {
            let parsed =
                command(&["session-diagnose", "--session", "seat", flag, "automation"]).unwrap();
            let request = build_request(&parsed).unwrap();
            let body: Value = serde_json::from_str(&request.body_json).unwrap();
            assert_eq!(body[field], "automation");
            assert_eq!(body["sessionKey"], "seat");
        }
        let bare = command(&["session-diagnose", "--session", "seat"]).unwrap();
        let bare_request = build_request(&bare).unwrap();
        assert_eq!(bare_request.path, "/agent/session-diagnose");
        assert_eq!(
            serde_json::from_str::<Value>(&bare_request.body_json).unwrap(),
            serde_json::json!({"sessionKey":"seat"})
        );
        for args in [
            vec!["session-diagnose", "--as-user", "nora"],
            vec![
                "session-diagnose",
                "--session",
                "seat",
                "--as-user",
                "nora",
                "--all",
            ],
        ] {
            assert!(command(&args).is_err());
        }
    }

    fn fixture(
        status: u16,
        body: String,
        delay: Duration,
    ) -> (
        Endpoint,
        std::thread::JoinHandle<Result<FixtureIo, &'static str>>,
    ) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = Endpoint {
            base: format!("http://{}", listener.local_addr().unwrap()),
            token: "CANARY_AUTH_229693e2".to_owned(),
            origin: Origin::Named,
        };
        let worker = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().map_err(|_| "accept")?;
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .map_err(|_| "read_timeout")?;
            stream
                .set_write_timeout(Some(Duration::from_secs(5)))
                .map_err(|_| "write_timeout")?;

            // Read the complete request before replying. Reading only once can
            // stop at the headers and turn the intended response-body test into
            // a client transport failure. Never include request bytes in errors.
            let mut received = Vec::new();
            let mut header_end = None;
            let mut declared_request_body_bytes = None;
            loop {
                let mut chunk = [0_u8; 1024];
                let count = stream.read(&mut chunk).map_err(|_| "request_read")?;
                if count == 0 {
                    return Err("request_incomplete");
                }
                received.extend_from_slice(&chunk[..count]);
                if received.len() > 8192 {
                    return Err("request_too_large");
                }

                if header_end.is_none() {
                    if let Some(end) = received.windows(4).position(|part| part == b"\r\n\r\n") {
                        let headers =
                            std::str::from_utf8(&received[..end]).map_err(|_| "request_headers")?;
                        let mut content_length = None;
                        for line in headers.lines().skip(1) {
                            let Some((name, value)) = line.split_once(':') else {
                                return Err("request_headers");
                            };
                            if name.eq_ignore_ascii_case("content-length") {
                                content_length = Some(
                                    value
                                        .trim()
                                        .parse::<usize>()
                                        .map_err(|_| "request_content_length")?,
                                );
                            }
                        }
                        header_end = Some(end + 4);
                        declared_request_body_bytes =
                            Some(content_length.ok_or("request_content_length_missing")?);
                    }
                }

                if let (Some(end), Some(body_bytes)) = (header_end, declared_request_body_bytes) {
                    if received.len() >= end + body_bytes {
                        break;
                    }
                }
            }

            let request_body_bytes_read = received.len() - header_end.ok_or("request_headers")?;
            std::thread::sleep(delay);
            let response = format!(
                "HTTP/1.1 {status} Fixture\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream
                .write_all(response.as_bytes())
                .map_err(|_| "response_write")?;
            Ok(FixtureIo {
                request_headers_complete: true,
                declared_request_body_bytes: declared_request_body_bytes
                    .ok_or("request_content_length_missing")?,
                request_body_bytes_read,
                response_bytes_to_write: response.len(),
                response_bytes_written: response.len(),
            })
        });
        (endpoint, worker)
    }

    #[test]
    fn oversized_and_secret_bearing_error_responses_are_not_printed() {
        for (status, body, expected) in [(200, "x".repeat(4097), "diagnostic_response_limit"),
            (503, r#"{"error":{"code":"CANARY_AUTH_SQL_229693e2","message":"CANARY_AUTH_SQL_229693e2"}}"#.to_owned(), "diagnostic_response_invalid")] {
            let (endpoint, worker) = fixture(status, body, Duration::ZERO);
            let request = build_request(&command(&["session-diagnose", "--session", "seat", "--as-user", "nora"]).unwrap()).unwrap();
            assert_eq!(send_to(&endpoint, &request).unwrap_err(), expected);
            let io = worker.join().expect("fixture thread panicked").expect(
                "fixture must consume the complete request and write the complete response",
            );
            assert!(io.request_headers_complete);
            assert_eq!(
                io.request_body_bytes_read,
                io.declared_request_body_bytes,
                "fixture must consume the declared request body"
            );
            assert_eq!(
                io.response_bytes_written, io.response_bytes_to_write,
                "fixture must complete the response write"
            );
        }
    }

    #[test]
    fn stalled_pre_connection_work_is_inside_the_absolute_deadline() {
        let started = Instant::now();
        let result = diagnostic_exchange(started + Duration::from_millis(40), |_| {
            // Models an uninterruptible resolver before any HTTP connection.
            std::thread::sleep(Duration::from_millis(250));
            Ok(None)
        });
        assert_eq!(result.unwrap_err(), "diagnostic_transport_unavailable");
        assert!(started.elapsed() < Duration::from_millis(200));
    }

    #[test]
    fn stalled_http_response_has_finite_client_deadline() {
        let (endpoint, worker) = fixture(
            200,
            r#"{"result":{}}"#.to_owned(),
            Duration::from_millis(2400),
        );
        let request = build_request(
            &command(&["session-diagnose", "--session", "seat", "--as-user", "nora"]).unwrap(),
        )
        .unwrap();
        let started = Instant::now();
        assert_eq!(
            send_to(&endpoint, &request).unwrap_err(),
            "diagnostic_transport_unavailable"
        );
        assert!(started.elapsed() < Duration::from_millis(2300));
        worker.join().unwrap();
    }
}
