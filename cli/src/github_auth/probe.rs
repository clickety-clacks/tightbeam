use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Output;
use std::time::{SystemTime, UNIX_EPOCH};

use sha2::{Digest, Sha256};

use super::bank::{BankLayout, Gh, ProbeError};
use super::redact::Scrubbed;
use super::{GithubState, GithubStatus, gh_config_dir};

pub(super) fn onboard_with(
    hostname: &str,
    remote: Option<&str>,
    base_dir: &Path,
    gh: impl Gh,
) -> Result<(), String> {
    let hostname = normalize_hostname(hostname)?;
    let remote = remote.map(str::trim).filter(|value| !value.is_empty());
    let mut status = probe_with(&hostname, &gh);

    match status.state {
        GithubState::MissingCli => return Err(status.detail.into_string()),
        GithubState::Live => {}
        _ => {
            eprintln!(
                "GitHub auth for {hostname} is not live ({state}); starting GitHub CLI login.",
                state = status.state.as_str()
            );
            // --insecure-storage is deliberate, not a fallback: the credential
            // must land in the banked GH_CONFIG_DIR as a 0600 file, because the
            // OS keyring is unreadable from the daemon-descended environments
            // that do project work. The storage mode is surfaced in the result
            // and in capability metadata rather than passing as implicit success.
            let login = gh.status(&[
                "auth",
                "login",
                "--hostname",
                &hostname,
                "--web",
                "--git-protocol",
                "https",
                "--insecure-storage",
            ])?;
            if !login.success() {
                return Err(format!(
                    "gh auth login for {hostname} exited with status {login}. Nothing was banked. \
                     Do not paste a PAT into an agent; rerun tightbeam onboard github --hostname {hostname}."
                ));
            }
            gh.secure_banked_files()?;
            status = probe_with(&hostname, &gh);
        }
    }

    if status.state != GithubState::Live {
        return Err(format!(
            "GitHub auth for {hostname} is still not live after onboarding: {}. \
             Do not paste a PAT into an agent.",
            status.detail
        ));
    }

    if let Some(remote) = remote {
        status = probe_git_remote(&status, remote, &gh);
        if status.state != GithubState::Live {
            let remote = Scrubbed::new(remote);
            return Err(format!(
                "GitHub repository auth for {remote} is not live: {}. \
                 Run tightbeam onboard github --hostname {hostname} and repair git auth; \
                 do not paste a PAT into an agent.",
                status.detail
            ));
        }
    }

    // gh may have created or reused files with an operator umask. Onboarding
    // cannot report success until every banked directory and file has the
    // bank layout's modes: operator-only 0700/0600, or — on a host provisioned
    // for the dedicated Cursor identity — the workspace grant's 0710/0750/0640,
    // which credential rotation must never revoke.
    gh.secure_banked_files()?;
    write_metadata(base_dir, &status, gh.bank_layout())?;
    println!(
        "{}",
        serde_json::to_string_pretty(&serde_json::json!({
            "status": "onboarded",
            "capability": "github",
            "hostname": status.hostname,
            "account": status.account,
            "gitProtocol": status.git_protocol,
            "gitRemote": status.git_remote.as_deref(),
            "gitReady": status.git_ready,
            "storage": "file",
            "configDir": gh_config_dir(base_dir),
            "metadata": metadata_path(base_dir, &hostname),
        }))
        .expect("JSON value serializes")
    );
    Ok(())
}

pub(super) fn normalize_hostname(hostname: &str) -> Result<String, String> {
    let hostname = hostname.trim();
    if hostname.is_empty() {
        return Err("--hostname must not be empty".to_owned());
    }
    if hostname.contains('/') || hostname.contains('@') || hostname.contains(':') {
        return Err(format!(
            "--hostname must be a GitHub hostname like github.com, got {hostname:?}"
        ));
    }
    let labels = hostname.split('.').collect::<Vec<_>>();
    if labels.iter().any(|label| label.is_empty())
        || labels
            .iter()
            .any(|label| label.starts_with('-') || label.ends_with('-'))
        || labels.iter().any(|label| {
            !label
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
        || matches!(hostname, "." | "..")
    {
        return Err(format!(
            "--hostname must be a DNS-style GitHub hostname like github.com, got {hostname:?}"
        ));
    }
    Ok(hostname.to_owned())
}

pub(super) fn probe_with(hostname: &str, gh: &impl Gh) -> GithubStatus {
    if gh.which_gh().is_none() {
        let search_path = std::env::var("PATH").unwrap_or_default();
        return GithubStatus {
            hostname: hostname.to_owned(),
            state: GithubState::MissingCli,
            failed_phase: "gh discovery",
            account: None,
            git_protocol: None,
            git_remote: None,
            git_ready: None,
            detail: Scrubbed::new(format!(
                "gh is missing from PATH; install GitHub CLI on this host and run \
                 tightbeam onboard github --hostname {hostname}. PATH searched: {search_path}"
            )),
        };
    }

    // No --active: older gh releases reject that flag, and the banked config
    // dir holds the one account onboarding signed in, so plain status matches.
    let status_args = ["auth", "status", "--hostname", hostname];
    let status = gh.output(&status_args);
    if let Ok(output) = status {
        if !output.status.success() {
            let detail = stderr_or_stdout(&output);
            // gh reports a rate-limited 403 exactly like a bad token ("The
            // token ... is invalid"), so ask GitHub how it answers this
            // account before calling the token invalid.
            let limit = if detail.to_ascii_lowercase().contains("invalid") {
                rate_limit_refusal(hostname, gh)
            } else {
                None
            };
            let (state, detail) = match limit {
                Some(limit) => (GithubState::RateLimited, rate_limited_detail(limit)),
                None => (GithubState::NeedsOnboarding, detail),
            };
            return GithubStatus {
                hostname: hostname.to_owned(),
                state,
                failed_phase: "gh auth status",
                account: None,
                git_protocol: None,
                git_remote: None,
                git_ready: None,
                detail: Scrubbed::new(detail),
            };
        }
    } else if let Err(error) = status {
        return GithubStatus {
            hostname: hostname.to_owned(),
            state: GithubState::Unknown,
            failed_phase: "gh auth status",
            account: None,
            git_protocol: None,
            git_remote: None,
            git_ready: None,
            detail: Scrubbed::new(error.command_message(&format!("gh {}", status_args.join(" ")))),
        };
    }

    let account_args = ["api", "--hostname", hostname, "user", "--jq", ".login"];
    let account = gh.output(&account_args);
    match account {
        Ok(output) if output.status.success() => {
            let account = String::from_utf8_lossy(&output.stdout).trim().to_owned();
            GithubStatus {
                hostname: hostname.to_owned(),
                state: GithubState::Live,
                failed_phase: "gh api",
                account: (!account.is_empty()).then_some(account),
                git_protocol: git_protocol(gh),
                git_remote: None,
                git_ready: None,
                detail: Scrubbed::new("gh api authenticated successfully"),
            }
        }
        Ok(output) => {
            let mut detail = stderr_or_stdout(&output);
            let state = classify_api_failure(&detail);
            if state == GithubState::RateLimited {
                if let Some(limit) = rate_limit_refusal(hostname, gh) {
                    detail = rate_limited_detail(limit);
                }
            }
            GithubStatus {
                hostname: hostname.to_owned(),
                state,
                failed_phase: "gh api",
                account: None,
                git_protocol: git_protocol(gh),
                git_remote: None,
                git_ready: None,
                detail: Scrubbed::new(detail),
            }
        }
        Err(error) => GithubStatus {
            hostname: hostname.to_owned(),
            state: GithubState::Unknown,
            failed_phase: "gh api",
            account: None,
            git_protocol: git_protocol(gh),
            git_remote: None,
            git_ready: None,
            detail: Scrubbed::new(error.command_message(&format!("gh {}", account_args.join(" ")))),
        },
    }
}

pub(super) fn probe_git_remote(status: &GithubStatus, remote: &str, gh: &impl Gh) -> GithubStatus {
    let output = gh.git_ls_remote(remote);
    match output {
        // The success path scrubs too: git_remote lands in stdout JSON and
        // capability.json, and a working credentialed URL is exactly the one
        // whose secret must not be persisted.
        Ok(output) if output.status.success() => GithubStatus {
            failed_phase: "git ls-remote",
            git_remote: Some(Scrubbed::new(remote)),
            git_ready: Some(true),
            ..status.clone()
        },
        Ok(output) => GithubStatus {
            state: GithubState::GitUnready,
            failed_phase: "git ls-remote",
            git_remote: Some(Scrubbed::new(remote)),
            git_ready: Some(false),
            detail: Scrubbed::new(stderr_or_stdout(&output)),
            ..status.clone()
        },
        Err(error) => GithubStatus {
            state: GithubState::Unknown,
            failed_phase: "git ls-remote",
            git_remote: Some(Scrubbed::new(remote)),
            git_ready: Some(false),
            detail: Scrubbed::new(error),
            ..status.clone()
        },
    }
}

pub(super) fn check_github_ready(
    hostname: &str,
    remote: Option<&str>,
    gh: &impl Gh,
) -> Result<(), String> {
    check_github_ready_with_template(hostname, remote, gh, None, None)
}

/// How long the hook reuses a good result before asking GitHub again. A
/// sign-in that has gone bad is caught by the first check after this.
const GOOD_RESULT_REUSE_SECS: u64 = 5 * 60;

/// `saved_in` is the base dir whose saved good results the check may reuse
/// and refresh; only the hook passes one. Doctor and onboarding probe live.
pub(super) fn check_github_ready_with_template(
    hostname: &str,
    remote: Option<&str>,
    gh: &impl Gh,
    text_template: Option<&str>,
    saved_in: Option<&Path>,
) -> Result<(), String> {
    if saved_in.is_some_and(|base_dir| saved_good_is_fresh(base_dir, hostname, remote)) {
        return Ok(());
    }

    let status = probe_with(hostname, gh);
    // The check guards the sign-in, not GitHub's quota: a valid sign-in whose
    // API rate limit is used up is reported and let through, so git keeps
    // working and API calls get GitHub's own rate-limit error.
    if status.state == GithubState::RateLimited {
        eprintln!("{}", rate_limited_notice(hostname, &status));
        return Ok(());
    }
    if status.state != GithubState::Live {
        return Err(github_refusal(hostname, remote, &status, text_template));
    }

    if let Some(remote) = remote {
        let status = probe_git_remote(&status, remote, gh);
        if status.state != GithubState::Live {
            return Err(github_refusal(
                hostname,
                Some(remote),
                &status,
                text_template,
            ));
        }
    }
    if let Some(base_dir) = saved_in {
        save_good(base_dir, hostname, remote);
    }
    Ok(())
}

/// The saved good result for one hostname and remote. The file name is a
/// hash of the two, so neither the remote URL nor any account name is
/// stored; the file holds only when the result was proven.
fn saved_good_path(base_dir: &Path, hostname: &str, remote: Option<&str>) -> PathBuf {
    let digest = Sha256::digest(format!("{hostname}\n{}", remote.unwrap_or_default()));
    let name = digest
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    base_dir
        .join("auth")
        .join("github")
        .join(hostname)
        .join(".tightbeam")
        .join("good-results")
        .join(format!("{name}.json"))
}

/// A saved good result younger than the reuse window. One that is missing,
/// unreadable, unparsable or from the future counts as absent.
fn saved_good_is_fresh(base_dir: &Path, hostname: &str, remote: Option<&str>) -> bool {
    let Ok(bytes) = fs::read(saved_good_path(base_dir, hostname, remote)) else {
        return false;
    };
    let Some(checked_at) = serde_json::from_slice::<serde_json::Value>(&bytes)
        .ok()
        .and_then(|saved| saved.get("checked_at_unix")?.as_u64())
    else {
        return false;
    };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    checked_at <= now && now - checked_at < GOOD_RESULT_REUSE_SECS
}

/// Saves a good result for the hostname and remote. It is written to a
/// temporary file and renamed into place, so a reader never sees half a file.
/// Saving is best effort: a failure only means the next check probes again.
fn save_good(base_dir: &Path, hostname: &str, remote: Option<&str>) {
    let path = saved_good_path(base_dir, hostname, remote);
    let Some(dir) = path.parent() else {
        return;
    };
    let checked_at = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let temporary = dir.join(format!(".{}.tmp", std::process::id()));
    let saved = fs::create_dir_all(dir)
        .and_then(|()| {
            fs::write(
                &temporary,
                format!("{{\"checked_at_unix\":{checked_at}}}\n"),
            )
        })
        .and_then(|()| fs::rename(&temporary, &path));
    if saved.is_err() {
        let _ = fs::remove_file(&temporary);
    }
}

fn github_refusal(
    hostname: &str,
    remote: Option<&str>,
    status: &GithubStatus,
    text_template: Option<&str>,
) -> String {
    let host = projected_host_label();
    github_refusal_for(&host, hostname, remote, status, text_template)
}

fn github_refusal_for(
    host: &str,
    hostname: &str,
    remote: Option<&str>,
    status: &GithubStatus,
    text_template: Option<&str>,
) -> String {
    let mut repair = format!("tightbeam onboard github --hostname {hostname}");
    if let Some(remote) = remote {
        repair.push_str(" --remote ");
        repair.push_str(Scrubbed::new(remote).as_str());
    }

    let values = [
        ("host", host),
        ("hostname", hostname),
        ("phase", status.failed_phase),
        ("state", status.state.as_str()),
        ("detail", status.detail.as_str()),
        ("repair", repair.as_str()),
    ];

    let template = text_template.unwrap_or(
        "Tightbeam cannot use GitHub from {host} for {hostname}: failed phase {phase}; {state}: {detail}. Run: {repair}. Do not paste a PAT into an agent.",
    );
    render_refusal_template(template, &values)
}

fn rate_limited_notice(hostname: &str, status: &GithubStatus) -> String {
    format!(
        "Tightbeam GitHub check from {host} for {hostname}: rate_limited: {detail}. \
         The command is allowed; GitHub API calls fail until the limit resets. \
         Signing in again will not help.",
        host = projected_host_label(),
        detail = status.detail.as_str()
    )
}

fn render_refusal_template(template: &str, values: &[(&str, &str)]) -> String {
    let mut output = String::with_capacity(template.len());
    let mut rest = template;

    while let Some(open) = rest.find('{') {
        output.push_str(&rest[..open]);
        let after_open = &rest[open + 1..];

        let Some(close) = after_open.find('}') else {
            output.push_str(&rest[open..]);
            return output;
        };

        let key = &after_open[..close];
        if let Some((_, value)) = values.iter().find(|(name, _)| *name == key) {
            output.push_str(value);
        } else {
            output.push('{');
            output.push_str(key);
            output.push('}');
        }

        rest = &after_open[close + 1..];
    }

    output.push_str(rest);
    output
}

fn projected_host_label() -> String {
    ["TIGHTBEAM_MACHINE", "TIGHTBEAM_LOCAL_HOST_NAME"]
        .iter()
        .find_map(|name| {
            std::env::var(name)
                .ok()
                .map(|value| value.trim().to_owned())
                .filter(|value| !value.is_empty())
        })
        .map(|host| format!("host {host}"))
        .unwrap_or_else(|| "this host".to_owned())
}

// Keyword sets are part of the cross-language contract: the Elixir brain
// (Tightbeam.GithubAuth.classify_api_failure/1) must classify identically —
// "invalid oauth token" and "not logged into any accounts" both mean
// needs_onboarding on both sides. "auth" deliberately catches oauth,
// authentication, and unauthorized.
fn classify_api_failure(detail: &str) -> GithubState {
    let down = detail.to_ascii_lowercase();
    if down.contains("rate limit") {
        GithubState::RateLimited
    } else if down.contains("scope") || down.contains("forbidden") || down.contains("403") {
        GithubState::InsufficientScope
    } else if down.contains("auth") || down.contains("not logged") || down.contains("401") {
        GithubState::NeedsOnboarding
    } else {
        GithubState::Unknown
    }
}

/// GitHub is refusing this account's API requests because its rate limit is
/// used up; `reset` is when the limit resets (Unix seconds), if GitHub said.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct RateLimit {
    reset: Option<i64>,
}

/// Whether GitHub refuses this account's API requests because its rate limit
/// is used up. Repeats an authenticated request with `-i` and reads the
/// answer's own status line, headers and body: a 403 or 429 carrying
/// `x-ratelimit-remaining: 0` or GitHub's "API rate limit exceeded" message
/// is a rate limit; a bad token gets 401. The
/// rate_limit endpoint cannot decide this: it has been seen to report quota
/// left in its core bucket while GitHub refused the account's requests as
/// over the limit. Anything else means "not rate limited", and a probe that
/// could not run prints its cause. Mirrors Tightbeam.GithubAuth.
fn rate_limit_refusal(hostname: &str, gh: &impl Gh) -> Option<RateLimit> {
    let output = match gh.output(&["api", "--hostname", hostname, "user", "-i"]) {
        Ok(output) => output,
        Err(cause) => {
            eprintln!("GitHub rate-limit probe failed: {}", cause.safe_summary());
            return None;
        }
    };
    parse_rate_limit_refusal(&String::from_utf8_lossy(&output.stdout))
}

fn parse_rate_limit_refusal(response: &str) -> Option<RateLimit> {
    let mut lines = response.lines();
    let status = lines.next()?.split_whitespace().nth(1)?;
    if status != "403" && status != "429" {
        return None;
    }
    let mut remaining = None;
    let mut reset = None;
    for line in lines.take_while(|line| !line.trim().is_empty()) {
        let Some((name, value)) = line.split_once(':') else {
            continue;
        };
        match name.trim().to_ascii_lowercase().as_str() {
            "x-ratelimit-remaining" => remaining = Some(value.trim().to_owned()),
            "x-ratelimit-reset" => reset = value.trim().parse::<i64>().ok(),
            _ => {}
        }
    }
    let says_rate_limited = response
        .to_ascii_lowercase()
        .contains("api rate limit exceeded");
    (remaining.as_deref() == Some("0") || says_rate_limited).then_some(RateLimit { reset })
}

fn rate_limited_detail(limit: RateLimit) -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or_default();
    let when = limit
        .reset
        .and_then(|reset| chrono::DateTime::from_timestamp(reset, 0).map(|at| (reset, at)))
        .map(|(reset, at)| {
            format!(
                "It resets at {} UTC, {}",
                at.format("%H:%M"),
                minutes_from_now(reset - now)
            )
        })
        .unwrap_or_else(|| "GitHub did not say when it resets".to_owned());
    format!(
        "GitHub's API rate limit for this account is used up. {when}. \
         The sign-in is fine"
    )
}

fn minutes_from_now(seconds: i64) -> String {
    let minutes = (seconds + 59) / 60;
    if minutes <= 1 {
        "in about a minute".to_owned()
    } else {
        format!("in about {minutes} minutes")
    }
}

fn git_protocol(gh: &impl Gh) -> Option<String> {
    let output = gh.output(&["config", "get", "git_protocol"]);
    git_protocol_from_output(output, &mut io::stderr().lock())
}

fn git_protocol_from_output(
    output: Result<Output, ProbeError>,
    stderr: &mut impl Write,
) -> Option<String> {
    let output = match output {
        Ok(output) => output,
        Err(cause) => {
            let _ = writeln!(
                stderr,
                "GitHub protocol probe failed: {}",
                cause.safe_summary()
            );
            return None;
        }
    };
    if output.status.success() {
        let protocol = String::from_utf8_lossy(&output.stdout).trim().to_owned();
        return (!protocol.is_empty()).then_some(protocol);
    }
    if output.status.code() != Some(1) || !output.stdout.is_empty() || !output.stderr.is_empty() {
        let _ = writeln!(stderr, "GitHub protocol probe failed: {}", output.status);
    }
    None
}

fn stderr_or_stdout(output: &Output) -> String {
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_owned();
    if !stderr.is_empty() {
        stderr
    } else {
        String::from_utf8_lossy(&output.stdout).trim().to_owned()
    }
}

fn metadata_path(base_dir: &Path, hostname: &str) -> PathBuf {
    base_dir
        .join("auth")
        .join("github")
        .join(hostname)
        .join(".tightbeam")
        .join("capability.json")
}

fn write_metadata(
    base_dir: &Path,
    status: &GithubStatus,
    layout: BankLayout,
) -> Result<(), String> {
    let path = metadata_path(base_dir, &status.hostname);
    let parent = path
        .parent()
        .ok_or_else(|| format!("metadata path has no parent: {}", path.display()))?;
    fs::create_dir_all(parent)
        .map_err(|error| format!("could not create {}: {error}", parent.display()))?;
    // The traversal dirs keep the bank layout (a provisioned host grants
    // them 0710); the metadata dirs are operator-only regardless.
    for dir in [base_dir.join("auth"), base_dir.join("auth").join("github")] {
        layout.apply(&dir, layout.traversal_mode())?;
    }
    for dir in [
        base_dir.join("auth").join("github").join(&status.hostname),
        parent.to_path_buf(),
    ] {
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))
            .map_err(|error| format!("could not set 0700 on {}: {error}", dir.display()))?;
    }

    let checked_at = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let body = serde_json::json!({
        "hostname": status.hostname,
        "account": status.account,
        "git_protocol": status.git_protocol,
        "git_remote": status.git_remote.as_deref(),
        "git_ready": status.git_ready,
        "checked_at_unix": checked_at,
        "status": status.state.as_str(),
        "source": "gh",
        "storage": "file",
        "config_dir": gh_config_dir(base_dir),
    });
    fs::write(
        &path,
        serde_json::to_vec_pretty(&body).expect("JSON value serializes"),
    )
    .map_err(|error| format!("could not write {}: {error}", path.display()))?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))
        .map_err(|error| format!("could not set 0600 on {}: {error}", path.display()))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::super::test_support::{FakeGh, out};
    use super::*;
    use std::os::unix::process::ExitStatusExt;

    #[test]
    fn classify_api_failure_matches_the_elixir_classifier_contract() {
        // The sentinel phrases that previously classified differently per side
        // (Tightbeam.GithubAuth has the mirror of this test).
        assert_eq!(
            classify_api_failure("invalid oauth token"),
            GithubState::NeedsOnboarding
        );
        assert_eq!(
            classify_api_failure("You are not logged into any accounts"),
            GithubState::NeedsOnboarding
        );
        assert_eq!(
            classify_api_failure("HTTP 401 unauthorized"),
            GithubState::NeedsOnboarding
        );
        assert_eq!(
            classify_api_failure("missing required scope"),
            GithubState::InsufficientScope
        );
        assert_eq!(
            classify_api_failure("HTTP 403 Forbidden"),
            GithubState::InsufficientScope
        );
        assert_eq!(
            classify_api_failure("connection reset by peer"),
            GithubState::Unknown
        );
    }

    #[test]
    fn refusal_template_matches_the_previous_message_and_renders_each_field_once() {
        let status = GithubStatus {
            hostname: "github.com".to_owned(),
            state: GithubState::MissingCli,
            failed_phase: "gh discovery",
            account: None,
            git_protocol: None,
            git_remote: None,
            git_ready: None,
            detail: Scrubbed::new("gh is missing from PATH"),
        };
        let template = "Tightbeam cannot use GitHub from {host} for {hostname}: failed phase {phase}; {state}: {detail}. Run: {repair}. Do not paste a PAT into an agent.";
        let expected = "Tightbeam cannot use GitHub from this host for github.com: failed phase gh discovery; missing_cli: gh is missing from PATH. Run: tightbeam onboard github --hostname github.com. Do not paste a PAT into an agent.";

        assert_eq!(
            github_refusal_for("this host", "github.com", None, &status, None),
            expected
        );
        assert_eq!(
            github_refusal_for("this host", "github.com", None, &status, Some(template)),
            expected
        );

        let literal_value = "value containing {host}";
        let rendered =
            render_refusal_template("{detail} / {unknown}", &[("detail", literal_value)]);
        assert_eq!(rendered, "value containing {host} / {unknown}");
    }

    #[test]
    fn optional_protocol_diagnoses_command_failures_without_command_output() {
        let mut warning = Vec::new();
        assert_eq!(
            git_protocol_from_output(Ok(out(1, "", "")), &mut warning),
            None
        );
        assert!(warning.is_empty());

        for cause in [
            ProbeError::Spawn(io::ErrorKind::NotFound.into()),
            ProbeError::Spawn(io::ErrorKind::PermissionDenied.into()),
            ProbeError::Read(io::Error::new(io::ErrorKind::BrokenPipe, "private-output")),
            ProbeError::Wait(io::Error::new(io::ErrorKind::Interrupted, "private-path")),
        ] {
            assert_eq!(git_protocol_from_output(Err(cause), &mut warning), None);
        }
        assert_eq!(
            git_protocol_from_output(
                Ok(out(2, "private-protocol", "private-command-output")),
                &mut warning,
            ),
            None
        );
        assert_eq!(
            String::from_utf8(warning).unwrap(),
            concat!(
                "GitHub protocol probe failed: could not launch command (NotFound)\n",
                "GitHub protocol probe failed: could not launch command (PermissionDenied)\n",
                "GitHub protocol probe failed: could not read command output (BrokenPipe)\n",
                "GitHub protocol probe failed: could not wait for command (Interrupted)\n",
                "GitHub protocol probe failed: exit status: 2\n",
            )
        );
    }

    #[test]
    fn onboarding_never_uses_with_token_and_writes_no_secret_metadata() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam-github-auth-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let gh = FakeGh::new(true)
            .output(
                &["auth", "status", "--hostname", "github.com"],
                out(1, "", "not logged in"),
            )
            .status(
                &[
                    "auth",
                    "login",
                    "--hostname",
                    "github.com",
                    "--web",
                    "--git-protocol",
                    "https",
                    "--insecure-storage",
                ],
                std::process::ExitStatus::from_raw(0),
            )
            .output(
                &["auth", "status", "--hostname", "github.com"],
                out(0, "", ""),
            )
            .output(
                &["api", "--hostname", "github.com", "user", "--jq", ".login"],
                out(0, "octo\n", ""),
            )
            .output(&["config", "get", "git_protocol"], out(0, "https\n", ""));
        onboard_with("github.com", None, &root, gh).unwrap();

        let metadata = fs::read_to_string(metadata_path(&root, "github.com")).unwrap();
        assert!(metadata.contains("\"status\": \"live\""));
        assert!(metadata.contains("\"account\": \"octo\""));
        assert!(metadata.contains("\"storage\": \"file\""));
        assert!(!metadata.contains("token"));
        assert!(!metadata.contains("PAT"));
        assert_eq!(
            fs::metadata(metadata_path(&root, "github.com"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        for dir in [
            root.join("auth"),
            root.join("auth/github"),
            root.join("auth/github/github.com"),
            root.join("auth/github/github.com/.tightbeam"),
        ] {
            assert_eq!(
                fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
                0o700,
                "{} must be private",
                dir.display()
            );
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn remote_git_failure_is_git_unready_not_live() {
        let gh = FakeGh::new(true)
            .output(
                &["auth", "status", "--hostname", "github.com"],
                out(0, "", ""),
            )
            .output(
                &["api", "--hostname", "github.com", "user", "--jq", ".login"],
                out(0, "octo\n", ""),
            )
            .output(&["config", "get", "git_protocol"], out(0, "https\n", ""))
            .git_output(
                "https://user:github_pat_secret@github.com/org/repo.git",
                out(
                    128,
                    "",
                    "remote: Repository not found for github_pat_secret\n",
                ),
            );
        let status = probe_with("github.com", &gh);
        let status = probe_git_remote(
            &status,
            "https://user:github_pat_secret@github.com/org/repo.git",
            &gh,
        );
        assert_eq!(status.state, GithubState::GitUnready);
        assert_eq!(status.git_ready, Some(false));
        assert!(!status.detail.contains("github_pat_secret"));
        assert!(!status.git_remote.unwrap().contains("github_pat_secret"));
    }

    #[test]
    fn invalid_hostname_refuses_before_running_gh() {
        assert!(normalize_hostname("").is_err());
        assert!(normalize_hostname("https://github.com").is_err());
        assert!(normalize_hostname("git@github.com").is_err());
        assert!(normalize_hostname(".").is_err());
        assert!(normalize_hostname("..").is_err());
        assert!(normalize_hostname("github..com").is_err());
        assert!(normalize_hostname("-github.com").is_err());
        assert!(normalize_hostname("github-.com").is_err());
        assert!(normalize_hostname("github_com").is_err());
    }

    #[test]
    fn onboarding_failure_scrubs_raw_provider_detail_at_the_status_boundary() {
        let gh = FakeGh::new(true)
            .output(
                &["auth", "status", "--hostname", "github.com"],
                out(1, "", "not logged in"),
            )
            .status(
                &[
                    "auth",
                    "login",
                    "--hostname",
                    "github.com",
                    "--web",
                    "--git-protocol",
                    "https",
                    "--insecure-storage",
                ],
                std::process::ExitStatus::from_raw(0),
            )
            .output(
                &["auth", "status", "--hostname", "github.com"],
                out(0, "", ""),
            )
            .output(
                &["api", "--hostname", "github.com", "user", "--jq", ".login"],
                out(
                    1,
                    "",
                    "invalid oauth token provider_error=ghp_fixture_EMBEDDED",
                ),
            )
            .output(&["config", "get", "git_protocol"], out(0, "https\n", ""));

        let error =
            onboard_with("github.com", None, Path::new("/unused-github-auth"), gh).unwrap_err();
        assert!(error.contains("provider_error=[redacted]"));
        assert!(!error.contains("ghp_fixture_EMBEDDED"));
    }

    #[test]
    fn onboarding_failure_scrubs_the_remote_and_provider_detail() {
        let remote = "https://x-access-token:ghp_REMOTE_SECRET_ABC@github.com/org/repo.git";
        let gh = FakeGh::new(true)
            .output(
                &["auth", "status", "--hostname", "github.com"],
                out(0, "", ""),
            )
            .output(
                &["api", "--hostname", "github.com", "user", "--jq", ".login"],
                out(0, "octo\n", ""),
            )
            .output(&["config", "get", "git_protocol"], out(0, "https\n", ""))
            .git_output(
                remote,
                out(
                    128,
                    "",
                    "provider_error=ghp_PROVIDER_SECRET authentication failed",
                ),
            );

        let error = onboard_with(
            "github.com",
            Some(remote),
            Path::new("/unused-github-auth"),
            gh,
        )
        .unwrap_err();
        assert!(error.contains("https://[redacted]@github.com/org/repo.git"));
        assert!(error.contains("provider_error=[redacted]"));
        assert!(!error.contains("ghp_REMOTE_SECRET_ABC"));
        assert!(!error.contains("ghp_PROVIDER_SECRET"));
    }
}
