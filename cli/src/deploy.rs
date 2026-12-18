//! `tightbeam deploy`: the supported install-and-restart step for a production
//! systemd host.
//!
//! The command records each production deploy with records Tightbeam already has:
//! a `deploy-attempt` progress attest and an owner wake before the host changes, and
//! a readback artifact, a `deploy-result` progress attest and a second owner wake
//! after. It adds no gateway verb, table or persisted state of its own.

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::dispatch::{self, Endpoint, RequestSpec};

pub const HELP: &str = r#"deploy --host HOST --service SERVICE --assignment ASG --approval (DR|ART)
       [--release-tag TAG --package FILE --sums SHA256SUMS --provenance release-provenance.json
        [--root /opt/tightbeam]]
       [--config ARTIFACT:/absolute/systemd/path ...] [--notice-wait 5m]
deploy --readback ATTEMPT --work-item WI [--assignment ASG]

The install-and-restart step for a production systemd host. Run it on that host,
in the Tightbeam session that holds ASG, an open assignment on the deploy's work
item.

What it records. Before it changes the host, it files a `deploy-attempt` progress
attest on ASG for each item (who, which item and SHA-256, which host and service,
which approval) and wakes the work item's owner. After the restart it records a
readback artifact (what the host reports), files a `deploy-result` progress attest
with one result (in-effect, not-in-effect, unchanged or unknown) and wakes the
owner again.

What it checks first. It refuses, changes nothing and records nothing unless:
ASG is open, held by the caller, and its work item is open; the approval is
either a decision request owned by the work item's owner, ruled `approve` by that
owner, or an artifact on the work item whose bytes match its recorded SHA-256 and
which holds one `deploy-approval decision=approve approvedBy=user:<owner> source=<where>`
line; the approved text holds exactly one change block,

  deploy-change host=<host> service=<service> restart=yes [reload=yes]
  deploy-item package sha256=<hex>
  deploy-item config sha256=<hex> path=<installed path>

naming this host and service, saying restart=yes (and reload=yes when a
configuration item is deployed), and listing every item of this run; and each
package matches its SHA256SUMS entry and each configuration artifact matches its
recorded SHA-256.

What it does. A package is staged and selected with the release's
tightbeam-select under --root (default /opt/tightbeam), as the upgrade procedure
does. A configuration item (a systemd unit file or .d drop-in for the service) is
written to its path, then systemd is reloaded once. The command then waits up to
--notice-wait (default 5m) for the owner's start notices to be delivered and
restarts the service once. If the notices are not delivered in time it does not
restart, records not-in-effect and says the restart is still owed. Host changes
run with the caller's own privileges.

--readback ATTEMPT --work-item WI reads the host again for an attempt whose result
is missing or unknown and files its result and owner notice on ASG (default: the
attempt's own assignment). It takes the host, service, item and path from the
recorded attempt line, never installs, reloads or restarts anything, and refuses
an attempt that already has a determinate result.

The command checks that the approval and records exist and match. It does not
prove or sign them. It does not stop someone who changes the host another way."#;

const DEFAULT_ROOT: &str = "/opt/tightbeam";
const DEFAULT_NOTICE_WAIT: Duration = Duration::from_secs(300);
const GATEWAY_RETURN_WAIT: Duration = Duration::from_secs(300);
/// Stands in for a hash when no file is at a configuration item's path.
const ABSENT: &str = "absent";

#[derive(Debug, Clone)]
struct ConfigArg {
    artifact: String,
    path: PathBuf,
}

#[derive(Debug, Clone)]
struct PackageArgs {
    release_tag: String,
    package: PathBuf,
    sums: PathBuf,
    provenance: PathBuf,
    root: PathBuf,
}

#[derive(Debug, Clone)]
struct RunArgs {
    host: String,
    service: String,
    assignment: String,
    approval: String,
    package: Option<PackageArgs>,
    configs: Vec<ConfigArg>,
    notice_wait: Duration,
}

#[derive(Debug, Clone)]
struct ReadbackArgs {
    attempt: String,
    work_item: String,
    assignment: Option<String>,
}

#[derive(Debug, Clone)]
enum Mode {
    Run(RunArgs),
    Readback(ReadbackArgs),
}

#[derive(Debug, Clone)]
enum ItemKind {
    Package {
        args: Option<PackageArgs>,
        release_tag: String,
        filename: String,
        commit: Option<String>,
    },
    Config {
        artifact: String,
        install_path: PathBuf,
    },
}

#[derive(Debug, Clone)]
struct DeployItem {
    kind: ItemKind,
    sha256: String,
    bytes: Vec<u8>,
}

impl DeployItem {
    fn id(&self) -> String {
        match &self.kind {
            ItemKind::Package {
                release_tag,
                filename,
                ..
            } => format!("{release_tag}/{filename}"),
            ItemKind::Config { artifact, .. } => artifact.clone(),
        }
    }

    fn path(&self) -> Option<String> {
        match &self.kind {
            ItemKind::Package { .. } => None,
            ItemKind::Config { install_path, .. } => {
                Some(install_path.to_string_lossy().into_owned())
            }
        }
    }
}

#[derive(Debug, Clone)]
struct ChangeItem {
    kind: String,
    sha256: String,
    path: Option<String>,
}

#[derive(Debug, Clone)]
struct ApprovedChange {
    host: String,
    service: String,
    reload: bool,
    items: Vec<ChangeItem>,
}

#[derive(Debug, Clone)]
struct Approval {
    id: String,
    basis_sha256: String,
    change: ApprovedChange,
}

#[derive(Debug, Clone)]
struct Prepared {
    owner: String,
    work_item_id: String,
    assignment_id: String,
    approval: Approval,
    items: Vec<DeployItem>,
}

#[derive(Debug, Clone)]
struct StartRecord {
    item: DeployItem,
    attempt_id: String,
    attest_id: Option<String>,
    wake_key: Option<String>,
    wake_prompt: Option<String>,
    wake_id: Option<String>,
    assignment_id: String,
    start_recorded_at_ms: Option<u64>,
    item_changed_at_ms: Option<u64>,
}

#[derive(Debug, Clone, Default)]
struct HostReadback {
    version: Option<Value>,
    baseline_version: Option<Value>,
    systemd: BTreeMap<String, String>,
    baseline_systemd: BTreeMap<String, String>,
    baseline_sha256: BTreeMap<String, String>,
    installed_sha256: BTreeMap<String, String>,
    observed_at_ms: u64,
    reload_at_ms: Option<u64>,
    reload_monotonic_us: Option<u64>,
    install_exit: Option<i32>,
    restart_exit: Option<i32>,
    notice_fired_observed_at_ms: Option<u64>,
    restart_attempted_at_ms: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ResultCode {
    InEffect,
    NotInEffect,
    Unchanged,
    Unknown,
}

impl ResultCode {
    fn as_str(self) -> &'static str {
        match self {
            Self::InEffect => "in-effect",
            Self::NotInEffect => "not-in-effect",
            Self::Unchanged => "unchanged",
            Self::Unknown => "unknown",
        }
    }
}

pub fn run(args: &[String]) -> Result<(), String> {
    let mode = parse_args(args)?;
    let cwd = std::env::current_dir().map_err(|error| error.to_string())?;
    let endpoint = dispatch::discover()?;
    let session = dispatch::current_session_key_from(&cwd)?;
    if endpoint.session_file().is_none() {
        return Err("deploy requires the caller's Tightbeam session identity".to_owned());
    }

    match mode {
        Mode::Run(args) => run_deploy(&endpoint, &session, &cwd, args),
        Mode::Readback(args) => readback(&endpoint, &session, &cwd, args),
    }
}

fn parse_args(args: &[String]) -> Result<Mode, String> {
    let mut values: BTreeMap<&str, String> = BTreeMap::new();
    let mut configs = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let flag = args[index].as_str();
        let Some(name) = flag.strip_prefix("--") else {
            return Err(format!("unexpected deploy argument: {flag}"));
        };
        let value = args
            .get(index + 1)
            .filter(|value| !value.starts_with("--"))
            .ok_or_else(|| format!("--{name} requires a value"))?;
        if name == "config" {
            let (artifact, path) = value
                .split_once(':')
                .filter(|(artifact, path)| !artifact.is_empty() && !path.is_empty())
                .ok_or_else(|| "--config must be ARTIFACT:/absolute/systemd/path".to_owned())?;
            configs.push(ConfigArg {
                artifact: artifact.to_owned(),
                path: PathBuf::from(path),
            });
        } else if values.insert(name, value.clone()).is_some() {
            return Err(format!("--{name} may be supplied only once"));
        }
        index += 2;
    }

    let allowed = [
        "host",
        "service",
        "assignment",
        "approval",
        "release-tag",
        "package",
        "sums",
        "provenance",
        "root",
        "notice-wait",
        "readback",
        "work-item",
    ];
    if let Some(name) = values.keys().find(|name| !allowed.contains(name)) {
        return Err(format!("unknown deploy option --{name}"));
    }

    if let Some(attempt) = values.get("readback") {
        if values
            .keys()
            .any(|name| !matches!(*name, "readback" | "work-item" | "assignment"))
            || !configs.is_empty()
        {
            return Err("--readback takes only --work-item and --assignment".to_owned());
        }
        return Ok(Mode::Readback(ReadbackArgs {
            attempt: attempt.clone(),
            work_item: required(&values, "work-item")?,
            assignment: values.get("assignment").cloned(),
        }));
    }
    if values.contains_key("work-item") {
        return Err("--work-item is valid only with --readback".to_owned());
    }

    let package_flags = ["release-tag", "package", "sums", "provenance"];
    let given = package_flags
        .iter()
        .filter(|name| values.contains_key(*name))
        .count();
    let package = match given {
        0 => {
            if values.contains_key("root") {
                return Err("--root is valid only with --package".to_owned());
            }
            None
        }
        4 => Some(PackageArgs {
            release_tag: required(&values, "release-tag")?,
            package: PathBuf::from(required(&values, "package")?),
            sums: PathBuf::from(required(&values, "sums")?),
            provenance: PathBuf::from(required(&values, "provenance")?),
            root: PathBuf::from(
                values
                    .get("root")
                    .cloned()
                    .unwrap_or_else(|| DEFAULT_ROOT.to_owned()),
            ),
        }),
        _ => {
            return Err(
                "a package deploy needs --release-tag, --package, --sums and --provenance together"
                    .to_owned(),
            );
        }
    };
    if package.is_none() && configs.is_empty() {
        return Err("deploy requires --package or at least one --config".to_owned());
    }
    let notice_wait = values
        .get("notice-wait")
        .map(|value| parse_duration(value))
        .transpose()?
        .unwrap_or(DEFAULT_NOTICE_WAIT);
    Ok(Mode::Run(RunArgs {
        host: required(&values, "host")?,
        service: required(&values, "service")?,
        assignment: required(&values, "assignment")?,
        approval: required(&values, "approval")?,
        package,
        configs,
        notice_wait,
    }))
}

fn required(values: &BTreeMap<&str, String>, name: &str) -> Result<String, String> {
    values
        .get(name)
        .filter(|value| !value.is_empty())
        .cloned()
        .ok_or_else(|| format!("--{name} is required"))
}

fn parse_duration(value: &str) -> Result<Duration, String> {
    let value = value.trim();
    let split = value
        .find(|ch: char| !ch.is_ascii_digit())
        .unwrap_or(value.len());
    let (digits, unit) = value.split_at(split);
    let count = digits
        .parse::<u64>()
        .map_err(|_| "--notice-wait must use Ns, Nm, or Nh".to_owned())?;
    let seconds = match unit {
        "s" => count,
        "m" => count.saturating_mul(60),
        "h" => count.saturating_mul(3600),
        _ => return Err("--notice-wait must use Ns, Nm, or Nh".to_owned()),
    };
    Ok(Duration::from_secs(seconds))
}

fn run_deploy(endpoint: &Endpoint, session: &str, cwd: &Path, args: RunArgs) -> Result<(), String> {
    let prepared = prepare(endpoint, session, &args)?;

    // Every item has its start record and owner notice before the host changes.
    let mut records = Vec::with_capacity(prepared.items.len());
    for item in prepared.items.clone() {
        records.push(start_record(endpoint, session, &prepared, item)?);
    }

    let mut host = HostReadback::default();
    collect_host_readback(endpoint, &args.service, &records, &mut host, true);
    let mut messages = Vec::new();

    for record in &mut records {
        match &record.item.kind {
            ItemKind::Package { args, filename, .. } => {
                let package = args
                    .as_ref()
                    .expect("a run's package item carries its args");
                record.item_changed_at_ms = Some(now_ms());
                match install_package(package, &record.item.sha256) {
                    Ok(()) => host.install_exit = Some(0),
                    Err((code, error)) => {
                        host.install_exit = Some(code);
                        messages.push(format!("package install {filename}: {error}"));
                    }
                }
            }
            ItemKind::Config { install_path, .. } => {
                record.item_changed_at_ms = Some(now_ms());
                if let Err(error) = fs::write(install_path, &record.item.bytes) {
                    messages.push(format!(
                        "configuration write {}: {error}",
                        install_path.display()
                    ));
                }
            }
        }
    }

    let has_config = records
        .iter()
        .any(|record| matches!(record.item.kind, ItemKind::Config { .. }));
    if has_config {
        match command_status("systemctl", &["daemon-reload"]) {
            Ok(0) => {
                host.reload_at_ms = Some(now_ms());
                host.reload_monotonic_us = monotonic_micros().ok();
            }
            Ok(code) => messages.push(format!("systemctl daemon-reload exited {code}")),
            Err(error) => messages.push(format!("systemctl daemon-reload: {error}")),
        }
    }

    let fired_at = wait_for_start_notices(endpoint, &prepared, &mut records, args.notice_wait)
        .map_err(|error| recovery_hint(error, &records, &prepared.work_item_id))?;
    host.notice_fired_observed_at_ms = fired_at;
    if fired_at.is_some() {
        host.restart_attempted_at_ms = Some(now_ms());
        match command_status("systemctl", &["restart", &args.service]) {
            Ok(code) => {
                host.restart_exit = Some(code);
                if code != 0 {
                    messages.push(format!("systemctl restart exited {code}"));
                }
            }
            Err(error) => messages.push(format!("systemctl restart: {error}")),
        }
        if !wait_for_gateway(endpoint, GATEWAY_RETURN_WAIT) {
            messages.push("the gateway did not answer /version after the restart".to_owned());
        }
    } else {
        messages.push(
            "the owner's start notice was not delivered within --notice-wait; the service was \
             not restarted and the restart is still owed"
                .to_owned(),
        );
    }

    collect_host_readback(endpoint, &args.service, &records, &mut host, false);
    host.observed_at_ms = now_ms();
    let results = records
        .iter()
        .map(|record| (record, result_for(record, &host, fired_at.is_some())))
        .collect::<Vec<_>>();
    let body = build_readback(&prepared, &results, &host, &messages);
    let readback = record_readback(endpoint, cwd, &prepared.work_item_id, &body)
        .map_err(|error| recovery_hint(error, &records, &prepared.work_item_id))?;

    for (record, result) in &results {
        finish(
            endpoint,
            &prepared,
            record,
            *result,
            &readback,
            &prepared.assignment_id,
            host.observed_at_ms,
        )
        .map_err(|error| recovery_hint(error, &records, &prepared.work_item_id))?;
    }
    if !messages.is_empty() {
        eprintln!("deploy recorded with issues: {}", messages.join("; "));
    }
    println!(
        "{}",
        serde_json::to_string_pretty(&body).expect("readback JSON serializes")
    );
    Ok(())
}

fn recovery_hint(error: String, records: &[StartRecord], work_item: &str) -> String {
    let attempts = records
        .iter()
        .map(|record| record.attempt_id.as_str())
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "{error}\nThe deploy result is not recorded. Once the gateway answers, run \
         `tightbeam deploy --readback <attempt> --work-item {work_item}` for each attempt: {attempts}"
    )
}

fn prepare(endpoint: &Endpoint, session: &str, args: &RunArgs) -> Result<Prepared, String> {
    let assignment = api(
        endpoint,
        "assignment-get",
        json!({"assignmentId": args.assignment}),
    )
    .map_err(|error| format!("deploy refused: assignment lookup failed: {error}"))?;
    let assignment = get(&assignment, "assignment").unwrap_or(&assignment);
    let work_item_id = string(assignment, "workItemId")
        .ok_or_else(|| "deploy refused: assignment has no work item".to_owned())?
        .to_owned();
    if string(assignment, "state") != Some("open") {
        return Err("deploy refused: assignment is not open".to_owned());
    }
    if string(assignment, "holderKey") != Some(session) {
        return Err("deploy refused: assignment is not held by the caller".to_owned());
    }
    let (_, work_item_state, owner) = work_item(endpoint, &work_item_id, "deploy refused")?;
    if work_item_state.as_deref() != Some("open") {
        return Err("deploy refused: work item is not open".to_owned());
    }

    let approval = load_approval(endpoint, &args.approval, &work_item_id, &owner)?;
    if approval.change.host != args.host {
        return Err("deploy refused: approved host does not match --host".to_owned());
    }
    if approval.change.service != args.service {
        return Err("deploy refused: approved service does not match --service".to_owned());
    }

    let mut items = Vec::new();
    if let Some(package) = &args.package {
        let filename = package
            .package
            .file_name()
            .and_then(|value| value.to_str())
            .ok_or_else(|| "deploy refused: package filename is not UTF-8".to_owned())?
            .to_owned();
        let commit = release_commit_from_provenance(&package.provenance)
            .or_else(|| release_commit_from_name(&filename));
        let bytes = fs::read(&package.package).map_err(|error| {
            format!(
                "deploy refused: cannot read package {}: {error}",
                package.package.display()
            )
        })?;
        let sha = sha256(&bytes);
        verify_sums(&package.sums, &filename, &sha)?;
        if !approval
            .change
            .items
            .iter()
            .any(|item| item.kind == "package" && item.sha256 == sha)
        {
            return Err(
                "deploy refused: package does not match an approved deploy-item line".to_owned(),
            );
        }
        items.push(DeployItem {
            kind: ItemKind::Package {
                args: Some(package.clone()),
                release_tag: package.release_tag.clone(),
                filename,
                commit,
            },
            sha256: sha,
            bytes: Vec::new(),
        });
    }

    for config in &args.configs {
        let bytes = read_config_artifact(endpoint, &config.artifact, "deploy refused")?;
        let sha = sha256(&bytes);
        let installed = config.path.to_string_lossy().into_owned();
        if !approval.change.items.iter().any(|item| {
            item.kind == "config"
                && item.sha256 == sha
                && item.path.as_deref() == Some(installed.as_str())
        }) {
            return Err(format!(
                "deploy refused: configuration artifact {} and path do not match an approved deploy-item line",
                config.artifact
            ));
        }
        items.push(DeployItem {
            kind: ItemKind::Config {
                artifact: config.artifact.clone(),
                install_path: config.path.clone(),
            },
            sha256: sha,
            bytes,
        });
    }

    if items
        .iter()
        .any(|item| matches!(item.kind, ItemKind::Config { .. }))
        && !approval.change.reload
    {
        return Err(
            "deploy refused: approval must say reload=yes for configuration items".to_owned(),
        );
    }
    Ok(Prepared {
        owner,
        work_item_id,
        assignment_id: args.assignment.clone(),
        approval,
        items,
    })
}

/// The work item response, its state and its owner.
fn work_item(
    endpoint: &Endpoint,
    work_item_id: &str,
    refusal: &str,
) -> Result<(Value, Option<String>, String), String> {
    let response = api(
        endpoint,
        "work-item-get",
        json!({"workItemId": work_item_id}),
    )
    .map_err(|error| format!("{refusal}: work item lookup failed: {error}"))?;
    let item = get(&response, "workItem").unwrap_or(&response);
    let owner = string(item, "ownerUserId")
        .filter(|owner| !owner.is_empty())
        .ok_or_else(|| format!("{refusal}: work item has no owner"))?
        .to_owned();
    let state = string(item, "state").map(str::to_owned);
    Ok((response, state, owner))
}

fn load_approval(
    endpoint: &Endpoint,
    id: &str,
    work_item_id: &str,
    owner: &str,
) -> Result<Approval, String> {
    let owner_principal = format!("user:{owner}");
    if id.starts_with("dr_") {
        let value = api(endpoint, "decision-request", json!({"request": id}))
            .map_err(|error| format!("deploy refused: approval lookup failed: {error}"))?;
        let request = get(&value, "decisionRequest").unwrap_or(&value);
        if string(request, "ownerUserId") != Some(owner) {
            return Err(
                "deploy refused: the decision request is not owned by the work item's owner"
                    .to_owned(),
            );
        }
        if !matches!(string(request, "status"), Some("ruled" | "consumed")) {
            return Err("deploy refused: the decision request is not ruled".to_owned());
        }
        if string(request, "decision") != Some("approve") {
            return Err("deploy refused: the decision request was not ruled approve".to_owned());
        }
        if string(request, "ruledBy") != Some(owner_principal.as_str()) {
            return Err(
                "deploy refused: the decision request was not ruled by the work item's owner"
                    .to_owned(),
            );
        }
        let question = string(request, "question").unwrap_or_default();
        let note = request
            .pointer("/context/note")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let change_text = format!("{question}\n{note}");
        return Ok(Approval {
            id: id.to_owned(),
            basis_sha256: sha256(change_text.as_bytes()),
            change: parse_change(&change_text)?,
        });
    }
    if !id.starts_with("art_") {
        return Err(
            "deploy refused: approval must be a decision request or artifact id".to_owned(),
        );
    }
    let artifact = api(endpoint, "artifact-get", json!({"artifactId": id}))
        .map_err(|error| format!("deploy refused: approval artifact lookup failed: {error}"))?;
    let artifact = get(&artifact, "artifact").unwrap_or(&artifact);
    if string(artifact, "workItemId") != Some(work_item_id) {
        return Err("deploy refused: approval artifact is not on this work item".to_owned());
    }
    let source = string(artifact, "originPath")
        .ok_or_else(|| "deploy refused: approval artifact has no path".to_owned())?;
    let bytes = fs::read(source).map_err(|error| {
        format!("deploy refused: cannot read the approval artifact's bytes: {error}")
    })?;
    let digest = sha256(&bytes);
    if string(artifact, "contentSha256") != Some(digest.as_str()) {
        return Err(
            "deploy refused: approval artifact bytes differ from its recorded SHA-256".to_owned(),
        );
    }
    let content = std::str::from_utf8(&bytes)
        .map_err(|_| "deploy refused: approval artifact is not UTF-8".to_owned())?;
    let approval_lines = content
        .lines()
        .filter(|line| line.split_whitespace().next() == Some("deploy-approval"))
        .collect::<Vec<_>>();
    if approval_lines.len() != 1 {
        return Err(
            "deploy refused: approval artifact must contain exactly one deploy-approval line"
                .to_owned(),
        );
    }
    let fields = keyed_line(
        approval_lines[0],
        "deploy-approval",
        &["decision", "approvedBy", "source"],
    )?;
    if fields.get("decision").map(String::as_str) != Some("approve") {
        return Err("deploy refused: the deploy-approval line does not say approve".to_owned());
    }
    if fields.get("approvedBy") != Some(&owner_principal) {
        return Err(
            "deploy refused: the deploy-approval line is not by the work item's owner".to_owned(),
        );
    }
    Ok(Approval {
        id: id.to_owned(),
        basis_sha256: digest,
        change: parse_change(content)?,
    })
}

fn parse_change(content: &str) -> Result<ApprovedChange, String> {
    let change_lines = content
        .lines()
        .filter(|line| line.split_whitespace().next() == Some("deploy-change"))
        .collect::<Vec<_>>();
    if change_lines.len() != 1 {
        return Err(
            "deploy refused: approval must contain exactly one deploy-change line".to_owned(),
        );
    }
    let parts = change_lines[0].split_whitespace().collect::<Vec<_>>();
    let order: &[&str] = if parts.len() == 5 {
        &["host", "service", "restart", "reload"]
    } else {
        &["host", "service", "restart"]
    };
    let fields = keyed_line(change_lines[0], "deploy-change", order).map_err(|_| {
        "deploy refused: the deploy-change line must be `deploy-change host=<host> \
         service=<service> restart=yes [reload=yes]`"
            .to_owned()
    })?;
    if fields.get("restart").map(String::as_str) != Some("yes") {
        return Err("deploy refused: the deploy-change line must say restart=yes".to_owned());
    }
    let reload = match fields.get("reload").map(String::as_str) {
        None => false,
        Some("yes") => true,
        Some(_) => {
            return Err(
                "deploy refused: the deploy-change line's reload must be yes when present"
                    .to_owned(),
            );
        }
    };

    let mut items = Vec::new();
    let mut hashes = HashSet::new();
    for line in content
        .lines()
        .filter(|line| line.split_whitespace().next() == Some("deploy-item"))
    {
        let parts = line.split_whitespace().collect::<Vec<_>>();
        let kind = parts.get(1).copied().unwrap_or_default();
        let expected: &[&str] = match kind {
            "package" => &["sha256"],
            "config" => &["sha256", "path"],
            _ => {
                return Err(format!(
                    "deploy refused: unsupported deploy-item kind {kind:?}"
                ));
            }
        };
        let fields = keyed_line(&parts[1..].join(" "), kind, expected)
            .map_err(|_| format!("deploy refused: malformed deploy-item {kind} line"))?;
        let sha = fields.get("sha256").cloned().unwrap_or_default();
        if !is_sha256(&sha) {
            return Err("deploy refused: a deploy-item SHA-256 is malformed".to_owned());
        }
        if !hashes.insert(sha.clone()) {
            return Err("deploy refused: two deploy-item lines share a SHA-256".to_owned());
        }
        items.push(ChangeItem {
            kind: kind.to_owned(),
            sha256: sha,
            path: fields.get("path").cloned(),
        });
    }
    if items.is_empty() {
        return Err("deploy refused: the change block has no deploy-item lines".to_owned());
    }
    Ok(ApprovedChange {
        host: fields["host"].clone(),
        service: fields["service"].clone(),
        reload,
        items,
    })
}

/// Parses `<prefix> key=value ...` with exactly the expected keys, in order.
fn keyed_line(
    line: &str,
    prefix: &str,
    expected: &[&str],
) -> Result<BTreeMap<String, String>, String> {
    let parts = line.split_whitespace().collect::<Vec<_>>();
    if parts.first().copied() != Some(prefix) || parts.len() != expected.len() + 1 {
        return Err(format!("deploy refused: malformed {prefix} line"));
    }
    let mut fields = BTreeMap::new();
    for (part, name) in parts[1..].iter().zip(expected) {
        match part.split_once('=') {
            Some((key, value)) if key == *name && !value.is_empty() => {
                fields.insert(key.to_owned(), value.to_owned());
            }
            _ => return Err(format!("deploy refused: malformed {prefix} line")),
        }
    }
    Ok(fields)
}

fn verify_sums(path: &Path, filename: &str, expected: &str) -> Result<(), String> {
    let content = fs::read_to_string(path)
        .map_err(|error| format!("deploy refused: cannot read SHA256SUMS: {error}"))?;
    let listed = content
        .lines()
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            let sha = fields.next()?;
            let name = fields.next()?.trim_start_matches('*');
            (name == filename).then_some(sha)
        })
        .collect::<Vec<_>>();
    if listed.len() != 1 || !listed[0].eq_ignore_ascii_case(expected) {
        return Err(
            "deploy refused: the package SHA-256 does not match its SHA256SUMS entry".to_owned(),
        );
    }
    Ok(())
}

/// The release's source commit, from `release-provenance.json`.
fn release_commit_from_provenance(path: &Path) -> Option<String> {
    let provenance: Value = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    string(&provenance, "commit")
        .filter(|commit| is_commit(commit))
        .map(str::to_ascii_lowercase)
}

/// Release packages are named `tightbeam-<version>-<os>-<arch>-<source-short-sha>.tgz`.
/// A package not named that way has no commit here, and its result reads as
/// unknown unless the provenance names one.
fn release_commit_from_name(filename: &str) -> Option<String> {
    filename
        .strip_prefix("tightbeam-")
        .and_then(|name| name.strip_suffix(".tgz"))
        .and_then(|stem| stem.rsplit('-').next())
        .filter(|commit| is_commit(commit))
        .map(str::to_ascii_lowercase)
}

fn is_commit(value: &str) -> bool {
    (7..=40).contains(&value.len()) && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn start_record(
    endpoint: &Endpoint,
    session: &str,
    prepared: &Prepared,
    item: DeployItem,
) -> Result<StartRecord, String> {
    let attempt_id = format!("dpa_{}", random_hex(16)?);
    let executor = session
        .rsplit_once(' ')
        .map(|(_, id)| id)
        .unwrap_or(session);
    let note = format!(
        "deploy-attempt {attempt_id} item={} sha256={} host={} service={} path={} approval={} basisSha256={} executor={executor}",
        item.id(),
        item.sha256,
        prepared.approval.change.host,
        prepared.approval.change.service,
        item.path().unwrap_or_else(|| "-".to_owned()),
        prepared.approval.id,
        prepared.approval.basis_sha256
    );
    let attest = api(
        endpoint,
        "attest",
        json!({"assignmentId": prepared.assignment_id, "kind": "progress", "note": note}),
    )
    .map_err(|error| format!("deploy stopped before changing the host: {error}"))?;
    let attest_id = attest_id(&attest).ok_or_else(|| {
        "deploy stopped before changing the host: attest returned no id".to_owned()
    })?;
    let wake_key = key()?;
    let wake_prompt = format!(
        "Deploy attempt {attempt_id} to {} ({} on {}) has started; its start record is attest {attest_id} on assignment {}.",
        prepared.approval.change.host,
        item.id(),
        prepared.approval.change.service,
        prepared.assignment_id
    );
    let wake = wake_owner(
        endpoint,
        &prepared.owner,
        &prepared.assignment_id,
        &wake_prompt,
        &wake_key,
    )
    .map_err(|error| format!("deploy stopped before changing the host: {error}"))?;
    Ok(StartRecord {
        item,
        attempt_id,
        start_recorded_at_ms: attest_ts(&attest),
        attest_id: Some(attest_id),
        wake_id: string(&wake, "wakeId").map(str::to_owned),
        wake_key: Some(wake_key),
        wake_prompt: Some(wake_prompt),
        assignment_id: prepared.assignment_id.clone(),
        item_changed_at_ms: None,
    })
}

fn wake_owner(
    endpoint: &Endpoint,
    owner: &str,
    assignment: &str,
    prompt: &str,
    idempotency_key: &str,
) -> Result<Value, String> {
    let request = RequestSpec {
        path: "/agent/dispatch",
        body_json: json!({
            "verb": "wake",
            "userId": owner,
            "params": {
                "prompt": prompt,
                "assignmentId": assignment,
                "idempotencyKey": idempotency_key
            }
        })
        .to_string(),
        attempt_context: None,
        receipt_base_override: None,
    };
    dispatch::send_to(endpoint, &request)?.ok_or_else(|| "wake returned no result".to_owned())
}

/// Waits until every start notice is delivered. Resending a wake with its own
/// idempotency key reads that wake back; a canceled notice is sent again.
fn wait_for_start_notices(
    endpoint: &Endpoint,
    prepared: &Prepared,
    records: &mut [StartRecord],
    limit: Duration,
) -> Result<Option<u64>, String> {
    let deadline = Instant::now() + limit;
    loop {
        let mut all_fired = true;
        for record in records.iter_mut() {
            let prompt = record
                .wake_prompt
                .clone()
                .expect("a run's record has a wake");
            let wake_key = record.wake_key.clone().expect("a run's record has a wake");
            let wake = wake_owner(
                endpoint,
                &prepared.owner,
                &record.assignment_id,
                &prompt,
                &wake_key,
            )?;
            record.wake_id = string(&wake, "wakeId").map(str::to_owned);
            match string(&wake, "state") {
                Some("fired") => continue,
                Some("canceled") => {
                    let replacement_key = key()?;
                    let replacement = wake_owner(
                        endpoint,
                        &prepared.owner,
                        &record.assignment_id,
                        &prompt,
                        &replacement_key,
                    )?;
                    record.wake_key = Some(replacement_key);
                    record.wake_id = string(&replacement, "wakeId").map(str::to_owned);
                    if string(&replacement, "state") == Some("fired") {
                        continue;
                    }
                }
                _ => {}
            }
            all_fired = false;
        }
        if all_fired {
            return Ok(Some(now_ms()));
        }
        if Instant::now() >= deadline {
            return Ok(None);
        }
        thread::sleep(Duration::from_millis(500));
    }
}

/// Stages and selects a release package with the release's own selector, as the
/// upgrade procedure does.
fn install_package(package: &PackageArgs, sha: &str) -> Result<(), (i32, String)> {
    let tools = std::env::temp_dir().join(format!(
        "tightbeam-deploy-{}",
        random_hex(8).map_err(|error| (1, error))?
    ));
    fs::create_dir_all(&tools).map_err(|error| (1, error.to_string()))?;
    let result = (|| {
        let package_path = package.package.to_string_lossy().into_owned();
        let tools_path = tools.to_string_lossy().into_owned();
        run_tool(
            "tar",
            &[
                "-xzf",
                &package_path,
                "-C",
                &tools_path,
                "tightbeam/bin/tightbeam-select",
            ],
        )?;
        let root = package.root.to_string_lossy().into_owned();
        let staging_selector = tools.join("tightbeam/bin/tightbeam-select");
        run_tool(
            &staging_selector.to_string_lossy(),
            &[
                "stage",
                "--root",
                &root,
                "--package",
                &package_path,
                "--checksums",
                &package.sums.to_string_lossy(),
                "--provenance",
                &package.provenance.to_string_lossy(),
            ],
        )?;
        let build = format!("sha256-{sha}");
        let selector = package
            .root
            .join("builds")
            .join(&build)
            .join("tightbeam/bin/tightbeam-select");
        run_tool(
            &selector.to_string_lossy(),
            &["select", "--root", &root, "--build", &build],
        )
    })();
    let _ = fs::remove_dir_all(&tools);
    result
}

fn run_tool(program: &str, args: &[&str]) -> Result<(), (i32, String)> {
    let output = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|error| (127, format!("could not run {program}: {error}")))?;
    if output.status.success() {
        return Ok(());
    }
    let code = output.status.code().unwrap_or(128);
    let detail = String::from_utf8_lossy(&output.stderr).trim().to_owned();
    Err((code, format!("{program} exited {code}: {detail}")))
}

fn command_status(program: &str, args: &[&str]) -> Result<i32, String> {
    let output = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("could not run {program}: {error}"))?;
    Ok(output.status.code().unwrap_or(128))
}

fn command_stdout(program: &str, args: &[&str]) -> Result<String, String> {
    let output = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("could not run {program}: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "{program} exited {}",
            output.status.code().unwrap_or(128)
        ));
    }
    String::from_utf8(output.stdout).map_err(|_| format!("{program} returned non-UTF-8 output"))
}

fn wait_for_gateway(endpoint: &Endpoint, limit: Duration) -> bool {
    let deadline = Instant::now() + limit;
    loop {
        if version(endpoint).is_ok() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_secs(1));
    }
}

fn collect_host_readback(
    endpoint: &Endpoint,
    service: &str,
    records: &[StartRecord],
    host: &mut HostReadback,
    baseline: bool,
) {
    let version = version(endpoint).ok();
    let systemd = systemd_properties(service).unwrap_or_default();
    let mut installed = BTreeMap::new();
    for record in records {
        if let ItemKind::Config { install_path, .. } = &record.item.kind {
            let key = install_path.to_string_lossy().into_owned();
            match fs::read(install_path) {
                Ok(bytes) => {
                    installed.insert(key, sha256(&bytes));
                }
                // The command never removes a file, so an absent file was never written.
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                    installed.insert(key, ABSENT.to_owned());
                }
                Err(_) => {}
            }
        }
    }
    if baseline {
        host.baseline_version = version.clone();
        host.baseline_systemd = systemd.clone();
        host.baseline_sha256 = installed.clone();
    }
    host.version = version;
    host.systemd = systemd;
    host.installed_sha256 = installed;
}

fn systemd_properties(service: &str) -> Result<BTreeMap<String, String>, String> {
    let output = command_stdout(
        "systemctl",
        &[
            "show",
            "--no-pager",
            "--property=NeedDaemonReload",
            "--property=FragmentPath",
            "--property=DropInPaths",
            "--property=ActiveState",
            "--property=ExecMainStartTimestampMonotonic",
            service,
        ],
    )?;
    Ok(output
        .lines()
        .filter_map(|line| line.split_once('='))
        .map(|(key, value)| (key.to_owned(), value.to_owned()))
        .collect())
}

fn monotonic_micros() -> Result<u64, String> {
    let mut now = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: `now` points to a writable timespec and CLOCK_MONOTONIC has no
    // other preconditions.
    let result = unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut now) };
    if result != 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    Ok((now.tv_sec as u64) * 1_000_000 + (now.tv_nsec as u64) / 1_000)
}

/// The result the readback shows for one item. A run that did not restart the
/// service records not-in-effect: the restart it needs is still owed.
fn result_for(record: &StartRecord, host: &HostReadback, restarted: bool) -> ResultCode {
    if !restarted {
        return ResultCode::NotInEffect;
    }
    match &record.item.kind {
        ItemKind::Package { commit, .. } => match commit {
            Some(commit) => package_result(commit, host),
            None => ResultCode::Unknown,
        },
        ItemKind::Config { install_path, .. } => {
            config_result(&record.item.sha256, &install_path.to_string_lossy(), host)
        }
    }
}

/// In effect when the service is active and `/version` reports the release's
/// source commit.
fn package_result(commit: &str, host: &HostReadback) -> ResultCode {
    let runs_release = |sha: &str| sha.starts_with(commit) || commit.starts_with(sha);
    let sha_of = |version: &Option<Value>| {
        version
            .as_ref()
            .and_then(|version| string(version, "sha"))
            .filter(|sha| !sha.is_empty())
            .map(str::to_owned)
    };
    let (Some(running), Some(active)) = (sha_of(&host.version), host.systemd.get("ActiveState"))
    else {
        return ResultCode::Unknown;
    };
    let before = sha_of(&host.baseline_version);
    if runs_release(&running) && active == "active" {
        return if before.as_deref().is_some_and(runs_release) {
            ResultCode::Unchanged
        } else {
            ResultCode::InEffect
        };
    }
    let nothing_changed = host.install_exit.is_some_and(|code| code != 0)
        && before.as_deref() == Some(running.as_str())
        && host.baseline_systemd.get("ActiveState") == Some(active);
    if nothing_changed {
        ResultCode::Unchanged
    } else {
        ResultCode::NotInEffect
    }
}

/// In effect when the installed file has the item's hash, systemd has loaded it
/// (no reload pending, and it is the unit file or one of its drop-ins), and the
/// service is active with a process started after the manager reload.
fn config_result(sha: &str, path: &str, host: &HostReadback) -> ResultCode {
    let Some(installed) = host.installed_sha256.get(path) else {
        return ResultCode::Unknown;
    };
    if installed == ABSENT {
        // No file at the path: this item made no change to the host, unless a
        // file was there before the run.
        return match host.baseline_sha256.get(path) {
            Some(before) if before != ABSENT => ResultCode::NotInEffect,
            _ => ResultCode::Unchanged,
        };
    }
    if installed != sha {
        return if host.baseline_sha256.get(path) == Some(installed) {
            ResultCode::Unchanged
        } else {
            ResultCode::NotInEffect
        };
    }
    match host.systemd.get("NeedDaemonReload").map(String::as_str) {
        None => return ResultCode::Unknown,
        Some("yes") => return ResultCode::NotInEffect,
        Some(_) => {}
    }
    let is_drop_in = Path::new(path)
        .parent()
        .and_then(Path::file_name)
        .and_then(|name| name.to_str())
        .is_some_and(|name| name.ends_with(".d"));
    let loaded = if is_drop_in {
        host.systemd
            .get("DropInPaths")
            .map(|value| value.split_whitespace().any(|entry| entry == path))
    } else {
        host.systemd.get("FragmentPath").map(|value| value == path)
    };
    match loaded {
        None => return ResultCode::Unknown,
        Some(false) => return ResultCode::NotInEffect,
        Some(true) => {}
    }
    match host.systemd.get("ActiveState").map(String::as_str) {
        None => return ResultCode::Unknown,
        Some("active") => {}
        Some(_) => return ResultCode::NotInEffect,
    }
    let started = host
        .systemd
        .get("ExecMainStartTimestampMonotonic")
        .and_then(|value| value.parse::<u64>().ok());
    match (host.reload_monotonic_us, started) {
        (Some(reload), Some(start)) if start > reload => {
            let was_in_effect = host.baseline_sha256.get(path).map(String::as_str) == Some(sha)
                && host
                    .baseline_systemd
                    .get("NeedDaemonReload")
                    .map(String::as_str)
                    == Some("no");
            if was_in_effect {
                ResultCode::Unchanged
            } else {
                ResultCode::InEffect
            }
        }
        (Some(_), Some(_)) => ResultCode::NotInEffect,
        // Without the reload time, readback cannot place the reload relative to
        // the service start.
        _ => ResultCode::Unknown,
    }
}

fn build_readback(
    prepared: &Prepared,
    results: &[(&StartRecord, ResultCode)],
    host: &HostReadback,
    messages: &[String],
) -> Value {
    let items = results
        .iter()
        .map(|(record, result)| {
            json!({
                "attemptId": record.attempt_id,
                "startAttestId": record.attest_id,
                "startNoticeWakeId": record.wake_id,
                "item": record.item.id(),
                "sha256": record.item.sha256,
                "path": record.item.path(),
                "startRecordedAtMs": record.start_recorded_at_ms,
                "itemChangedAtMs": record.item_changed_at_ms,
                "result": result.as_str()
            })
        })
        .collect::<Vec<_>>();
    json!({
        "schema": "tightbeam-deploy-readback/v1",
        "host": prepared.approval.change.host,
        "service": prepared.approval.change.service,
        "ownerUserId": prepared.owner,
        "workItemId": prepared.work_item_id,
        "assignmentId": prepared.assignment_id,
        "approval": prepared.approval.id,
        "basisSha256": prepared.approval.basis_sha256,
        "observedAtMs": host.observed_at_ms,
        "version": host.version,
        "versionBefore": host.baseline_version,
        "systemd": host.systemd,
        "systemdBefore": host.baseline_systemd,
        "installedSha256": host.installed_sha256,
        "installedSha256Before": host.baseline_sha256,
        "installExit": host.install_exit,
        "reloadAtMs": host.reload_at_ms,
        "reloadMonotonicUs": host.reload_monotonic_us,
        "noticeFiredObservedAtMs": host.notice_fired_observed_at_ms,
        "restartAttemptedAtMs": host.restart_attempted_at_ms,
        "restartExit": host.restart_exit,
        "items": items,
        "messages": messages
    })
}

fn record_readback(
    endpoint: &Endpoint,
    cwd: &Path,
    work_item: &str,
    body: &Value,
) -> Result<Value, String> {
    let dir = cwd.join(".tightbeam-deploy-readbacks");
    fs::create_dir_all(&dir)
        .map_err(|error| format!("cannot create the readback directory: {error}"))?;
    let path = dir.join(format!("readback-{}.json", random_hex(12)?));
    let encoded = serde_json::to_vec_pretty(body).expect("readback serializes");
    fs::write(&path, &encoded).map_err(|error| format!("cannot write the readback: {error}"))?;
    let digest = sha256(&encoded);
    let artifact = api(
        endpoint,
        "artifact-record",
        json!({
            "kind": "report",
            "title": "Tightbeam deploy readback",
            "originPath": path.to_string_lossy(),
            "workItemId": work_item,
            "contentSha256": digest,
            "allowUnpinned": true
        }),
    )
    .map_err(|error| {
        format!(
            "the readback was written to {} but not recorded: {error}",
            path.display()
        )
    })?;
    let artifact = get(&artifact, "artifact").unwrap_or(&artifact);
    let artifact_id = string(artifact, "artifactId")
        .ok_or_else(|| "artifact-record returned no artifact id".to_owned())?;
    Ok(json!({"artifactId": artifact_id, "sha256": digest}))
}

/// Files the `deploy-result` attest and the owner's result notice.
fn finish(
    endpoint: &Endpoint,
    prepared: &Prepared,
    record: &StartRecord,
    result: ResultCode,
    readback: &Value,
    assignment: &str,
    host_observed_at_ms: u64,
) -> Result<(), String> {
    let occurred = match result {
        ResultCode::Unknown => "unknown".to_owned(),
        _ => host_observed_at_ms.to_string(),
    };
    let readback_id = string(readback, "artifactId").unwrap_or_default();
    let note = format!(
        "deploy-result {} result={} occurredAtMs={occurred} readback={readback_id}",
        record.attempt_id,
        result.as_str(),
    );
    let attest = api(
        endpoint,
        "attest",
        json!({"assignmentId": assignment, "kind": "progress", "note": note}),
    )
    .map_err(|error| format!("the deploy-result attest was refused: {error}"))?;
    let attest_id =
        attest_id(&attest).ok_or_else(|| "the deploy-result attest returned no id".to_owned())?;
    let prompt = format!(
        "Deploy attempt {} to {} recorded result {}; result attest {attest_id}, readback {readback_id}.",
        record.attempt_id,
        prepared.approval.change.host,
        result.as_str()
    );
    wake_owner(endpoint, &prepared.owner, assignment, &prompt, &key()?)?;
    Ok(())
}

fn readback(
    endpoint: &Endpoint,
    session: &str,
    cwd: &Path,
    args: ReadbackArgs,
) -> Result<(), String> {
    let refusal = "deploy readback refused";
    let (work, _, owner) = work_item(endpoint, &args.work_item, refusal)?;
    let assignments = work
        .get("assignments")
        .and_then(Value::as_array)
        .ok_or_else(|| format!("{refusal}: the work item's assignments are unavailable"))?;

    let start_prefix = format!("deploy-attempt {} ", args.attempt);
    let result_prefix = format!("deploy-result {} ", args.attempt);
    let mut starts = Vec::new();
    let mut results = Vec::new();
    for assignment in assignments {
        let Some(assignment_id) = string(assignment, "id") else {
            continue;
        };
        let page = api(endpoint, "attests", json!({"assignmentId": assignment_id}))
            .map_err(|error| format!("{refusal}: attest lookup failed: {error}"))?;
        for attest in page
            .get("attests")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let note = string(attest, "note").unwrap_or_default();
            if note.starts_with(&start_prefix) {
                starts.push((assignment_id.to_owned(), attest.clone()));
            } else if note.starts_with(&result_prefix) {
                results.push(note.to_owned());
            }
        }
    }
    if starts.len() != 1 {
        return Err(format!(
            "{refusal}: expected one deploy-attempt line for {} on this work item, found {}",
            args.attempt,
            starts.len()
        ));
    }
    if results
        .iter()
        .any(|note| !note.split_whitespace().any(|part| part == "result=unknown"))
    {
        return Err(format!(
            "{refusal}: attempt already has a determinate result"
        ));
    }

    let (original_assignment, start) = starts.pop().expect("one start attest");
    let line = parse_start(string(&start, "note").unwrap_or_default(), &args.attempt)?;
    let assignment_id = args.assignment.unwrap_or(original_assignment);
    let assignment = api(
        endpoint,
        "assignment-get",
        json!({"assignmentId": assignment_id}),
    )
    .map_err(|error| format!("{refusal}: assignment lookup failed: {error}"))?;
    let assignment = get(&assignment, "assignment").unwrap_or(&assignment);
    if string(assignment, "state") != Some("open")
        || string(assignment, "holderKey") != Some(session)
        || string(assignment, "workItemId") != Some(args.work_item.as_str())
    {
        return Err(format!(
            "{refusal}: the result is filed on an open assignment you hold on the same work \
             item; pass --assignment"
        ));
    }

    let kind = if line.path == "-" {
        let (release_tag, filename) = line
            .item
            .split_once('/')
            .ok_or_else(|| format!("{refusal}: the attempt's package id is malformed"))?;
        ItemKind::Package {
            args: None,
            release_tag: release_tag.to_owned(),
            filename: filename.to_owned(),
            commit: release_commit_from_name(filename),
        }
    } else {
        ItemKind::Config {
            artifact: line.item.clone(),
            install_path: PathBuf::from(&line.path),
        }
    };
    let record = StartRecord {
        item: DeployItem {
            kind,
            sha256: line.sha256.clone(),
            bytes: Vec::new(),
        },
        attempt_id: args.attempt.clone(),
        attest_id: string(&start, "id").map(str::to_owned),
        wake_key: None,
        wake_prompt: None,
        wake_id: None,
        assignment_id: assignment_id.clone(),
        start_recorded_at_ms: number(&start, "ts"),
        item_changed_at_ms: None,
    };
    let prepared = Prepared {
        owner,
        work_item_id: args.work_item.clone(),
        assignment_id: assignment_id.clone(),
        approval: Approval {
            id: line.approval.clone(),
            basis_sha256: line.basis_sha256.clone(),
            change: ApprovedChange {
                host: line.host.clone(),
                service: line.service.clone(),
                reload: false,
                items: Vec::new(),
            },
        },
        items: vec![record.item.clone()],
    };

    let mut host = HostReadback::default();
    collect_host_readback(
        endpoint,
        &line.service,
        std::slice::from_ref(&record),
        &mut host,
        false,
    );
    host.observed_at_ms = now_ms();
    // Readback sees the host as it is now. It has no reload time, so a
    // configuration item that is otherwise loaded reads as unknown.
    let result = result_for(&record, &host, true);
    let body = build_readback(&prepared, &[(&record, result)], &host, &[]);
    let artifact = record_readback(endpoint, cwd, &args.work_item, &body)?;
    finish(
        endpoint,
        &prepared,
        &record,
        result,
        &artifact,
        &assignment_id,
        host.observed_at_ms,
    )?;
    println!(
        "{}",
        serde_json::to_string_pretty(&body).expect("readback JSON serializes")
    );
    Ok(())
}

#[derive(Debug, Clone)]
struct StartLine {
    item: String,
    sha256: String,
    host: String,
    service: String,
    path: String,
    approval: String,
    basis_sha256: String,
}

fn parse_start(note: &str, attempt: &str) -> Result<StartLine, String> {
    let first = note.lines().next().unwrap_or_default();
    let rest = first
        .strip_prefix(&format!("deploy-attempt {attempt} "))
        .ok_or_else(|| "deploy readback refused: the attempt line is malformed".to_owned())?;
    let fields = keyed_line(
        &format!("deploy-attempt {rest}"),
        "deploy-attempt",
        &[
            "item",
            "sha256",
            "host",
            "service",
            "path",
            "approval",
            "basisSha256",
            "executor",
        ],
    )
    .map_err(|_| "deploy readback refused: the attempt line is malformed".to_owned())?;
    Ok(StartLine {
        item: fields["item"].clone(),
        sha256: fields["sha256"].clone(),
        host: fields["host"].clone(),
        service: fields["service"].clone(),
        path: fields["path"].clone(),
        approval: fields["approval"].clone(),
        basis_sha256: fields["basisSha256"].clone(),
    })
}

fn read_config_artifact(
    endpoint: &Endpoint,
    artifact_id: &str,
    refusal: &str,
) -> Result<Vec<u8>, String> {
    let artifact = api(endpoint, "artifact-get", json!({"artifactId": artifact_id}))
        .map_err(|error| format!("{refusal}: configuration artifact lookup failed: {error}"))?;
    let artifact = get(&artifact, "artifact").unwrap_or(&artifact);
    let source = string(artifact, "originPath")
        .ok_or_else(|| format!("{refusal}: configuration artifact {artifact_id} has no path"))?;
    let bytes = fs::read(source).map_err(|error| {
        format!("{refusal}: cannot read configuration artifact {artifact_id}: {error}")
    })?;
    let sha = sha256(&bytes);
    if string(artifact, "contentSha256") != Some(sha.as_str()) {
        return Err(format!(
            "{refusal}: configuration artifact {artifact_id} bytes do not match its recorded SHA-256"
        ));
    }
    Ok(bytes)
}

fn api(endpoint: &Endpoint, verb: &str, params: Value) -> Result<Value, String> {
    let request = RequestSpec {
        path: "/agent/dispatch",
        body_json: json!({"verb": verb, "params": params}).to_string(),
        attempt_context: None,
        receipt_base_override: None,
    };
    dispatch::send_to(endpoint, &request)?.ok_or_else(|| format!("{verb} returned no result"))
}

fn version(endpoint: &Endpoint) -> Result<Value, String> {
    let request = RequestSpec {
        path: "/version",
        body_json: String::new(),
        attempt_context: None,
        receipt_base_override: None,
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    dispatch::send_to_with_deadline(endpoint, &request, Some(deadline))?
        .ok_or_else(|| "/version returned no result".to_owned())
}

fn attest_id(response: &Value) -> Option<String> {
    response
        .pointer("/attest/id")
        .and_then(Value::as_str)
        .or_else(|| string(response, "id"))
        .map(str::to_owned)
}

fn attest_ts(response: &Value) -> Option<u64> {
    response
        .pointer("/attest/ts")
        .and_then(Value::as_u64)
        .or_else(|| number(response, "ts"))
}

fn sha256(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn is_sha256(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn random_hex(bytes: usize) -> Result<String, String> {
    let mut buffer = vec![0_u8; bytes];
    fs::File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut buffer))
        .map_err(|error| format!("random id unavailable: {error}"))?;
    Ok(buffer.iter().map(|byte| format!("{byte:02x}")).collect())
}

fn key() -> Result<String, String> {
    random_hex(16)
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or_default()
}

fn string<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    get(value, key).and_then(Value::as_str)
}

fn number(value: &Value, key: &str) -> Option<u64> {
    get(value, key).and_then(Value::as_u64)
}

fn get<'a>(value: &'a Value, key: &str) -> Option<&'a Value> {
    value.get(key)
}
