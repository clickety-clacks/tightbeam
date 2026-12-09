//! Interactive `setup` and `assimilate` ceremonies.

use std::fs;
use std::io::{self, IsTerminal, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{ChildStdout, Command as ProcessCommand, ExitStatus, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::Engine;
use sha2::{Digest, Sha256};

use crate::args::{AssimilateArgs, Identity};
use crate::child_process::{
    RunError, Supervised, exited_without_reaping, nonblocking, reset_sigchld_before_spawn,
    supervise,
};
use crate::dispatch::{self, Endpoint, RequestSpec};
use crate::harnesses::{self, HarnessCatalog, Onboarding};
use crate::onboard_emit::{self, Deliverable, Notified};
use crate::preflight;

/// Onboarding ceremony for a provider command. The test-only fixture provider
/// is resolved here, inside the provider-literal inventory, so it never needs a
/// provider-specific branch in the descriptor-driven registry module.
pub(crate) fn onboarding(command: &str) -> Option<Onboarding> {
    #[cfg(test)]
    if command == "fixture-provider" {
        return Some(Onboarding::Fixture);
    }

    harnesses::onboarding(command)
}

/// Read the staging path out of a `begin` phase response.
///
/// The wire is camelCase in BOTH directions: `router.ex`'s `wire_value/1` lower-camelizes
/// every atom key on the way out, so the gateway's `staging_path` (gateway.ex, onboard
/// begin) ships as `stagingPath`. This read used `"staging_path"` and therefore could
/// never match — `onboard` failed with "onboarding did not return a staging path" on
/// every machine, for every provider, before any network call to the provider. The
/// request side was camelCase all along (`asUser`), so only the response read was wrong.
///
/// Split out as a pure function purely so the wire shape can be pinned by a test;
/// `dispatch::send` does its own I/O and cannot be exercised from a unit test.
fn staging_path(ready: &serde_json::Value) -> Result<&str, String> {
    ready
        .get("stagingPath")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "onboarding did not return a staging path".to_owned())
}

fn native_claude_executable(ready: &serde_json::Value) -> Result<&Path, String> {
    ready
        .get("claudeExecutable")
        .and_then(serde_json::Value::as_str)
        .map(Path::new)
        .filter(|path| path.is_absolute())
        .ok_or_else(|| "onboarding did not return an absolute Claude executable".to_owned())
}

fn lease_id(ready: &serde_json::Value) -> Result<&str, String> {
    ready
        .get("leaseId")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "onboarding did not return a lease identity".to_owned())
}

/// How long the gateway's lease on this ceremony runs, read off the same `begin` reply as
/// the staging path (and camelCase for the same reason).
///
/// The ceremony watchdog and the server-side lease must expire together, so the TTL is one
/// fact owned by `production_config` and carried on the wire. A gateway too old to send it
/// falls back to the CLI's own bound rather than running unbounded.
fn lease_timeout(ready: &serde_json::Value) -> Duration {
    ready
        .get("leaseTtlMs")
        .and_then(serde_json::Value::as_u64)
        .map_or(CEREMONY_FALLBACK_TIMEOUT, Duration::from_millis)
}

fn lease_deadline(ready: &serde_json::Value, now: Instant) -> Instant {
    now + lease_timeout(ready)
}

/// The owner user id the gateway names on the `begin` reply, so the CLI can
/// wake THAT user with the sign-in URL+code. Absent on a gateway too old to send it or a
/// caller with no owner (a process principal) -- the emission then degrades loudly rather
/// than waking no one. Pure so the wire shape can be pinned by a test.
fn owner_user_id(ready: &serde_json::Value) -> Option<String> {
    ready
        .get("ownerUserId")
        .and_then(serde_json::Value::as_str)
        .filter(|owner| !owner.is_empty())
        .map(str::to_owned)
}

type HarnessLoader<'a> = dyn Fn(&Endpoint, Instant) -> Result<Option<HarnessCatalog>, String> + 'a;

/// The gateway sender the ceremony uses to emit the sign-in delivery (operator wake) --
/// type-erased like `HarnessLoader` so `Ceremony` stays a plain struct rather than growing a
/// generic parameter for it.
type SendRequest<'a> = dyn Fn(&Endpoint, &RequestSpec, Option<Instant>) -> Result<Option<serde_json::Value>, String>
    + 'a;

struct Ceremony<'a> {
    endpoint: &'a Endpoint,
    deadline: Instant,
    load_harnesses: &'a HarnessLoader<'a>,
    // Emission context: who to attribute the wake to, how to send it, which
    // provider/machine the delivery names, and the owner user to wake (absent on an older
    // gateway or a non-owned caller -> the CLI degrades loudly).
    identity: &'a Identity,
    send: &'a SendRequest<'a>,
    provider: &'a str,
    machine: Option<&'a str>,
    owner_user_id: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
struct StageFailure {
    reason: String,
    interrupted: bool,
}

impl From<String> for StageFailure {
    fn from(reason: String) -> Self {
        Self {
            reason,
            interrupted: false,
        }
    }
}

impl From<RunError> for StageFailure {
    fn from(error: RunError) -> Self {
        Self {
            interrupted: error.is_interrupted(),
            reason: error.to_string(),
        }
    }
}

pub fn onboard<S, H>(
    identity: &Identity,
    provider: &str,
    api_key: bool,
    daemon_credential: bool,
    local_endpoint: Option<&str>,
    provider_name: Option<&str>,
    endpoint: &Endpoint,
    send_request: S,
    load_harnesses: H,
) -> Result<(), String>
where
    S: Fn(&Endpoint, &RequestSpec, Option<Instant>) -> Result<Option<serde_json::Value>, String>,
    H: Fn(&Endpoint, Instant) -> Result<Option<HarnessCatalog>, String>,
{
    onboard_with_cursor_prerequisite_and_provisioning(
        identity,
        provider,
        api_key,
        daemon_credential,
        local_endpoint,
        provider_name,
        endpoint,
        send_request,
        load_harnesses,
        crate::cursor_execution_identity::require_onboard_prerequisite,
        dispatch::provisioned(),
    )
}

#[allow(clippy::too_many_arguments)]
fn onboard_with_cursor_prerequisite_and_provisioning<S, H, P>(
    identity: &Identity,
    provider: &str,
    api_key: bool,
    daemon_credential: bool,
    local_endpoint: Option<&str>,
    provider_name: Option<&str>,
    endpoint: &Endpoint,
    send_request: S,
    load_harnesses: H,
    cursor_prerequisite: P,
    provisioned: dispatch::Provisioned,
) -> Result<(), String>
where
    S: Fn(&Endpoint, &RequestSpec, Option<Instant>) -> Result<Option<serde_json::Value>, String>,
    H: Fn(&Endpoint, Instant) -> Result<Option<HarnessCatalog>, String>,
    P: Fn(&str) -> Result<(), String>,
{
    let machine = onboard_machine(
        optional_setting("TIGHTBEAM_MACHINE").filter(|name| !name.is_empty()),
        provisioned,
    )?;
    if onboarding(provider) == Some(Onboarding::CursorApiKey) {
        let cursor_machine = machine.clone().unwrap_or_else(this_host);
        cursor_prerequisite(&cursor_machine)?;
    }
    onboard_for_machine(
        identity,
        provider,
        api_key,
        daemon_credential,
        local_endpoint,
        provider_name,
        endpoint,
        machine.as_deref(),
        send_request,
        load_harnesses,
    )
}

#[allow(clippy::too_many_arguments)]
fn onboard_for_machine<S, H>(
    identity: &Identity,
    provider: &str,
    api_key: bool,
    daemon_credential: bool,
    local_endpoint: Option<&str>,
    provider_name: Option<&str>,
    endpoint: &Endpoint,
    machine: Option<&str>,
    send_request: S,
    load_harnesses: H,
) -> Result<(), String>
where
    S: Fn(&Endpoint, &RequestSpec, Option<Instant>) -> Result<Option<serde_json::Value>, String>,
    H: Fn(&Endpoint, Instant) -> Result<Option<HarnessCatalog>, String>,
{
    let implementation = onboarding(provider)
        .ok_or_else(|| format!("no supported onboarding ceremony for {provider}"))?;
    if implementation == Onboarding::AntigravityNativeLogin {
        if api_key || daemon_credential {
            return Err("Antigravity uses its native terminal sign-in.".to_owned());
        }
        return onboard_antigravity(
            identity,
            endpoint,
            machine,
            io::stdin().is_terminal(),
            send_request,
            |mut command| command.status(),
        );
    }
    let named_endpoint = implementation == Onboarding::NamedOpenAiEndpoint;
    let kind = if named_endpoint || api_key || daemon_credential {
        "apiKey"
    } else {
        "subscription"
    };
    let native_source = native_onboard_source(provider, kind);
    let begin = dispatch::build_onboard_phase_request(
        identity,
        provider,
        "begin",
        kind,
        machine,
        None,
        None,
        daemon_credential
            .then_some("daemonCredential")
            .or(native_source),
    );
    let ready = send_request(endpoint, &begin, None)?;
    let deadline = ready.as_ref().map_or_else(
        || Instant::now() + CEREMONY_FALLBACK_TIMEOUT,
        |ready| lease_deadline(ready, Instant::now()),
    );
    let ceremony = Ceremony {
        endpoint,
        deadline,
        load_harnesses: &load_harnesses,
        identity,
        send: &send_request,
        provider,
        machine,
        owner_user_id: ready.as_ref().and_then(owner_user_id),
    };
    let ready = match ready {
        Some(ready) => ready,
        None => {
            let reason = "onboarding did not return a staging path";
            return Err(cancel_after_begin(
                identity,
                provider,
                kind,
                machine,
                None,
                None,
                reason,
                &ceremony,
                &send_request,
            ));
        }
    };
    let lease_id = match lease_id(&ready) {
        Ok(lease_id) => lease_id,
        Err(reason) => {
            return Err(cancel_after_begin(
                identity,
                provider,
                kind,
                machine,
                None,
                None,
                &reason,
                &ceremony,
                &send_request,
            ));
        }
    };

    if daemon_credential {
        let finish = dispatch::build_onboard_phase_request(
            identity,
            provider,
            "finish",
            kind,
            machine,
            Some(lease_id),
            None,
            None,
        );
        let outcome = match send_request(ceremony.endpoint, &finish, Some(ceremony.deadline)) {
            Ok(reply) => onboarded_outcome(reply),
            Err(reason) => Err(reason),
        };
        return match outcome {
            Ok(result) => {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&result).expect("JSON value serializes")
                );
                Ok(())
            }
            Err(reason) => Err(cancel_after_begin(
                identity,
                provider,
                kind,
                machine,
                Some(lease_id),
                None,
                &reason,
                &ceremony,
                &send_request,
            )),
        };
    }

    let staging = match staging_path(&ready) {
        Ok(staging) => staging,
        Err(reason) => {
            return Err(cancel_after_begin(
                identity,
                provider,
                kind,
                machine.as_deref(),
                Some(lease_id),
                None,
                &reason,
                &ceremony,
                &send_request,
            ));
        }
    };

    let staged: Result<(), StageFailure> = if named_endpoint {
        run_local_openai_onboarding(
            staging,
            provider_name
                .ok_or_else(|| "tightbeam onboard local-openai requires --name NAME".to_owned())?,
            local_endpoint.ok_or_else(|| {
                "tightbeam onboard local-openai requires --endpoint URL".to_owned()
            })?,
            api_key,
            machine,
            &ceremony,
        )
        .map_err(StageFailure::from)
    } else if api_key {
        run_api_key_onboarding(provider, staging, machine, &ceremony).map_err(StageFailure::from)
    } else if native_source.is_some() {
        native_claude_executable(&ready)
            .map_err(StageFailure::from)
            .and_then(|claude| run_anthropic_onboarding(claude, staging, &ceremony))
    } else {
        run_provider_onboarding(provider, staging, &ceremony)
    };

    if let Err(failure) = staged {
        if native_source.is_none() {
            report_cleanup(
                fs::remove_dir_all(staging),
                "remove onboarding staging",
                true,
            );
        }
        if failure.interrupted {
            let reason = failure.reason;
            let cancel = dispatch::build_onboard_phase_request(
                identity,
                provider,
                "cancel",
                kind,
                machine,
                Some(lease_id),
                None,
                native_source,
            );
            if let Err(cause) = send_request(ceremony.endpoint, &cancel, Some(ceremony.deadline)) {
                ceremony_warning(format_args!(
                    "Onboarding cancellation failed {}",
                    cancellation_diagnostic(&cause)
                ));
            }
            return Err(reason);
        }
        let reason = failure.reason;
        let classified = if reason.contains("unsupported (no subscription)") {
            Some("unsupported_no_subscription")
        } else {
            None
        };
        return Err(cancel_after_begin(
            identity,
            provider,
            kind,
            machine,
            Some(lease_id),
            classified,
            &reason,
            &ceremony,
            &send_request,
        ));
    }

    let finish = dispatch::build_onboard_phase_request(
        identity,
        provider,
        "finish",
        kind,
        machine,
        Some(lease_id),
        None,
        native_source,
    );
    let outcome = match send_request(ceremony.endpoint, &finish, Some(ceremony.deadline)) {
        Ok(reply) => onboarded_outcome(reply),
        Err(reason) => Err(reason),
    };
    match outcome {
        Ok(result) => {
            println!(
                "{}",
                serde_json::to_string_pretty(&result).expect("JSON value serializes")
            );
        }
        Err(reason) => {
            if native_source.is_none() {
                report_cleanup(
                    fs::remove_dir_all(staging),
                    "remove onboarding staging",
                    true,
                );
            }
            return Err(cancel_after_begin(
                identity,
                provider,
                kind,
                machine,
                Some(lease_id),
                None,
                &reason,
                &ceremony,
                &send_request,
            ));
        }
    }
    Ok(())
}

fn onboard_antigravity<S, R>(
    identity: &Identity,
    endpoint: &Endpoint,
    machine: Option<&str>,
    terminal: bool,
    send: S,
    run: R,
) -> Result<(), String>
where
    S: FnOnce(
        &Endpoint,
        &RequestSpec,
        Option<Instant>,
    ) -> Result<Option<serde_json::Value>, String>,
    R: FnOnce(ProcessCommand) -> io::Result<ExitStatus>,
{
    if !terminal {
        return Err(
            "Run tightbeam onboard antigravity in a terminal on the execution host.".into(),
        );
    }
    let begin = dispatch::build_onboard_phase_request(
        identity,
        "antigravity",
        "begin",
        "subscription",
        machine,
        None,
        None,
        None,
    );
    let plan = send(
        endpoint,
        &begin,
        Some(Instant::now() + Duration::from_secs(130)),
    )?
    .ok_or("The gateway did not return a native Antigravity login plan.")?;
    let path = |field| {
        plan[field]
            .as_str()
            .filter(|value| Path::new(value).is_absolute())
    };
    let (Some(binary), Some(home)) = (path("binary"), path("home")) else {
        return Err("The gateway did not return verified Antigravity paths.".into());
    };
    if plan["status"] != "native_login"
        || machine.is_some_and(|expected| plan["machine"].as_str() != Some(expected))
    {
        return Err("The gateway did not confirm the selected Antigravity execution host.".into());
    }

    // Render only a fixed vendor ceremony. The gateway supplies paths, never a
    // command or credential. Verify the local binary again before the exec.
    let releases: Vec<serde_json::Value> =
        serde_json::from_str(include_str!("../../priv/antigravity/releases.json"))
            .expect("invalid packaged Antigravity releases");
    let pins: serde_json::Map<String, serde_json::Value> = releases
        .into_iter()
        .map(|pin| {
            (
                pin["sha256"]
                    .as_str()
                    .expect("missing packaged Antigravity digest")
                    .to_owned(),
                pin,
            )
        })
        .collect();
    let request = serde_json::json!({"binary": binary, "home": home, "pins": pins});
    let mut command = ProcessCommand::new("/usr/bin/python3");
    command.args([
        "-I",
        "-c",
        include_str!("../../priv/antigravity/target_runtime.py"),
        "login",
        &request.to_string(),
    ]);
    command
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());
    match run(command) {
        Ok(status) if status.success() => Ok(()),
        Ok(status) => match status.code() {
            Some(code) => Err(format!(
                "Antigravity sign-in did not complete (exit {code}). Retry on the execution host."
            )),
            None => Err(
                "Antigravity sign-in did not complete (terminated by signal). Retry on the execution host."
                    .into(),
            ),
        },
        Err(error) => Err(format!(
            "Could not start Antigravity sign-in on the execution host: {error}"
        )),
    }
}

/// The gateway has to SAY it onboarded. A 2xx only says the request arrived.
///
/// This is the artifact check one layer out, and the same mistake it was: an exit code was
/// read as "codex produced a credential", and here a transport success was read as "the
/// gateway installed one". Every 2xx reached `Ok(())`, including a body with no `result`
/// at all -- `dispatch::parse_response` answers `Ok(None)` for that -- so a gateway that
/// returned `{}` would have the CLI report a completed onboarding it had never been told
/// about.
///
/// The current gateway cannot emit that shape; it answers `status: "onboarded"`
/// (gateway.ex:2495) or an error envelope. That is not a reason to skip the check. The CLI
/// and the gateway are versioned and deployed separately -- there is a fleet updater
/// because they drift -- so "the peer would never send that" is a statement about one
/// version of the peer, and the CLI is the half that has to survive meeting another.
///
/// One condition only. No retry, no negotiation, no version sniffing: the CLI either was
/// told the credential is installed, or it was not.
pub(crate) fn onboarded_outcome(
    reply: Option<serde_json::Value>,
) -> Result<serde_json::Value, String> {
    let Some(result) = reply else {
        return Err(FINISH_UNCONFIRMED.to_owned());
    };
    match result.get("status").and_then(serde_json::Value::as_str) {
        Some("onboarded") => Ok(result),
        _ => Err(FINISH_UNCONFIRMED.to_owned()),
    }
}

/// Deliberately silent about what the gateway DID send. The reply is unrecognised, so any
/// reading of it here would be a guess printed with the authority of a diagnosis.
const FINISH_UNCONFIRMED: &str = "the gateway accepted the finish request but did not confirm the credential was \
     installed: its reply did not say `status: \"onboarded\"`. Nothing about this host's \
     credential can be assumed either way -- run `tightbeam doctor` to see what is \
     actually installed, and re-run the ceremony if it is not there.";

// Retain the local deadline refusal or controlled classes from the machine
// reading. Never print free-form messages or request fields.
fn cancellation_diagnostic(error: &str) -> String {
    if error == "gateway request refused because the onboarding lease expired" {
        return "(lease_expired): onboarding lease expired before cancellation was confirmed"
            .to_owned();
    }

    let diagnostic = error
        .lines()
        .last()
        .and_then(|line| serde_json::from_str::<serde_json::Value>(line).ok());
    if let Some(diagnostic) = diagnostic {
        match diagnostic
            .pointer("/error/code")
            .and_then(serde_json::Value::as_str)
        {
            Some("transport_failed") => {
                let kind = match diagnostic
                    .pointer("/error/kind")
                    .and_then(serde_json::Value::as_str)
                {
                    Some("ConnectionFailed") => "ConnectionFailed",
                    Some("Dns") => "Dns",
                    Some("Io") => "Io",
                    _ => "transport_failed",
                };
                return format!("({kind}): gateway transport failed");
            }
            Some("response_unreadable") => {
                return "(response_unreadable): could not read the gateway response".to_owned();
            }
            Some("response_undecodable") => {
                return "(response_undecodable): could not decode the gateway response".to_owned();
            }
            _ => {}
        }
        if let Some(status) = diagnostic["httpStatus"]
            .as_u64()
            .filter(|status| (100..=599).contains(status))
        {
            return format!("(HTTP): gateway returned status {status}");
        }
    }
    "(request): cancellation was not confirmed".to_owned()
}

fn cancel_after_begin<S>(
    identity: &Identity,
    provider: &str,
    kind: &str,
    machine: Option<&str>,
    lease_id: Option<&str>,
    classified: Option<&str>,
    reason: &str,
    ceremony: &Ceremony<'_>,
    send_request: &S,
) -> String
where
    S: Fn(&Endpoint, &RequestSpec, Option<Instant>) -> Result<Option<serde_json::Value>, String>,
{
    let cancel = dispatch::build_onboard_phase_request(
        identity,
        provider,
        "cancel",
        kind,
        machine,
        lease_id,
        classified,
        native_onboard_source(provider, kind),
    );
    match send_request(ceremony.endpoint, &cancel, Some(ceremony.deadline)) {
        // Every cancel failure stays beside the primary one; the cancel was still sent
        // either way. A new line, not "; ", so a gateway failure's JSON line in either
        // reason stays whole.
        Err(cancel_reason) => format!("{reason}\n{cancel_reason}"),
        Ok(_) => reason.to_owned(),
    }
}

/// Which machine this ceremony acts on.
///
/// The gateway defaults an unnamed onboarding machine to its OWN hostname
/// (`gateway.ex`, `params[:machine] || Placement.local_host_name()`). On the gateway host
/// that is right. On a satellite it is a trap: the gateway stages the credential into its
/// own directories while the provider CLI writes into the satellite's, and `finish` then
/// reads an absent file and reports a TOKEN failure -- blaming the credential for what is
/// really a wrong-host error.
///
/// So an unnamed machine is only allowed where it is correct. Everywhere else this
/// REFUSES rather than deriving a name, because the value must match the name
/// `assimilate` registered (`default_assimilate_name`, i.e. the ssh destination minus any
/// user) and that is not necessarily this host's `uname -n`. A guess that misses produces
/// `unknown_host` from the gateway, which tells the operator less than naming the
/// variable does.
fn onboard_machine(
    from_env: Option<String>,
    provisioned: dispatch::Provisioned,
) -> Result<Option<String>, String> {
    if let Some(name) = from_env {
        return Ok(Some(name));
    }
    match provisioned {
        dispatch::Provisioned::GatewayHost => Ok(None),
        dispatch::Provisioned::Satellite {
            machine: Some(name),
        } => Ok(Some(name)),
        dispatch::Provisioned::Satellite { machine: None } => Err(unnamed_machine(
            "this satellite's gateway.json has a URL but does not name this machine; restarting \
             the gateway rewrites it for every registered host",
        )),
        dispatch::Provisioned::Absent => Err(unnamed_machine(
            "there is no gateway.json here, so this machine cannot say what it is \
             registered as",
        )),
    }
}

fn unnamed_machine(because: &str) -> String {
    format!(
        "cannot tell which machine to onboard: {because}. Set TIGHTBEAM_MACHINE to this \
         host's REGISTERED name -- the name given to `tightbeam assimilate`, which \
         defaults to the ssh destination without any user@ prefix -- and re-run. Without \
         it the gateway would onboard ITSELF instead of this machine."
    )
}

/// How long a ceremony may hold the terminal before the watchdog reaps it.
///
/// The gateway's `begin` reply carries the lease TTL it just started, so the CLI bound and
/// the server bound are one fact with one home. This fallback covers only a gateway too old
/// to send the field; a permanent second constant here would drift from `production_config`
/// the first time either side is tuned.
const CEREMONY_FALLBACK_TIMEOUT: Duration = Duration::from_secs(1_800);

/// Hands the controlling terminal to a child's process group, and takes it back on drop.
///
/// A ceremony child must lead its OWN process group so the watchdog can signal the whole
/// tree (`script` -> `claude` -> node) without ever signalling the CLI itself. But a new
/// process group is a BACKGROUND group, and a background process that reads the controlling
/// terminal is stopped with SIGTTIN. Measured under a pty before this was written:
///
///     NEW-PGRP CHILD:   60878 TN   sh -c read x; echo GOT-INPUT
///     SAME-PGRP CHILD:  read succeeded, GOT-INPUT printed
///
/// State T. A watchdog built the obvious way parks the ceremony against the terminal --
/// manufacturing exactly the orphan it exists to reap. Handing the terminal over is what
/// keeps an interactive ceremony interactive.
struct TerminalHandoff {
    fd: libc::c_int,
    previous: libc::pid_t,
}

impl TerminalHandoff {
    fn to(pgid: libc::pid_t) -> Option<Self> {
        let fd = libc::STDIN_FILENO;
        // Not a tty (piped, or a test): there is no terminal to hand over, and
        // tcsetpgrp would fail. The watchdog still works; nothing can SIGTTIN.
        if unsafe { libc::isatty(fd) } != 1 {
            return None;
        }
        let previous = unsafe { libc::tcgetpgrp(fd) };
        if previous < 0 {
            return None;
        }
        set_terminal_group(fd, pgid).then_some(Self { fd, previous })
    }
}

impl Drop for TerminalHandoff {
    fn drop(&mut self) {
        set_terminal_group(self.fd, self.previous);
    }
}

/// SIGTTOU is ignored across the call because the RESTORE is issued by this process after
/// it has become a background process -- and tcsetpgrp from a background process raises
/// SIGTTOU at itself, whose default action stops it. Without this the CLI is stopped by its
/// own cleanup.
fn set_terminal_group(fd: libc::c_int, pgid: libc::pid_t) -> bool {
    unsafe {
        let saved = libc::signal(libc::SIGTTOU, libc::SIG_IGN);
        let moved = libc::tcsetpgrp(fd, pgid) == 0;
        libc::signal(libc::SIGTTOU, saved);
        moved
    }
}

/// Run an interactive ceremony bounded by `deadline`, terminating its whole process group if
/// it outlives that. `what` names the ceremony in the expiry error: "lease expired" alone does
/// not tell an operator which process was killed on their terminal.
///
/// codex self-limits its device-auth at 15 minutes. `claude setup-token` does not, and an
/// abandoned one was found alive after two days against a deleted binary -- that asymmetry
/// is why this wrapper exists rather than trusting the vendor CLIs.
/// `stdin` is written to the child and the pipe closed immediately: a ceremony
/// that consumes a secret must read it from a pipe, never from argv, and a child
/// that reads to EOF deadlocks against a pipe left open. `None` leaves stdin
/// exactly as the caller configured it -- the interactive ceremonies inherit the
/// terminal and must keep doing so.
fn run_bounded(
    command: ProcessCommand,
    what: &str,
    deadline: Instant,
    stdin: Option<&[u8]>,
) -> Result<ExitStatus, String> {
    run_bounded_inner(command, what, deadline, stdin).map_err(|error| error.to_string())
}

fn run_bounded_inner(
    mut command: ProcessCommand,
    what: &str,
    deadline: Instant,
    stdin: Option<&[u8]>,
) -> Result<ExitStatus, RunError> {
    unsafe {
        command.pre_exec(|| {
            if libc::setpgid(0, 0) == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }

    let (_, status) = supervise(command, what, deadline, |supervised| {
        attend(supervised, stdin)
    })?;
    Ok(status)
}

/// Feed the child its input, show the operator its output, and wait for it to finish.
///
/// Every way out of here is a returned value, including the setup steps at the top: a
/// child whose stdout cannot be made non-blocking, or whose stdin will not take the key,
/// is terminated by `supervise` rather than left running behind a `?`.
fn attend(supervised: &mut Supervised, stdin: Option<&[u8]>) -> Result<(), RunError> {
    // Set the group on this side too: the child may not have reached its own setpgid yet,
    // and the terminal handoff below needs the group to exist. Both sides racing to set the
    // same value is the standard job-control fix; the redundant call is harmless.
    let pgid = supervised.pgid();
    unsafe {
        libc::setpgid(pgid, pgid);
    }

    let _terminal = TerminalHandoff::to(pgid);

    // The child is in its new (background) group from the instant it execs, but the handoff
    // above cannot happen until after spawn returns. A child that reaches a terminal read
    // inside that window takes SIGTTIN and STOPS -- and once the terminal is its own,
    // nothing would ever CONT it: the ceremony would hang forever holding a lease. One
    // SIGCONT after the handoff closes the window. It is a no-op for a child that never
    // stopped, which is the overwhelmingly common case.
    unsafe {
        libc::killpg(pgid, libc::SIGCONT);
    }

    // AFTER the handoff, so a child stopped against the terminal is running again before
    // anything waits on it to drain a pipe.
    if let Some(bytes) = stdin {
        deliver(supervised, bytes)?;
    }

    loop {
        // Asked before the signal is read, so that a child which exited and a TERM which
        // arrived in the same instant are both known to the same iteration.
        let leader_exited = supervised.exited()?;

        if let Some(error) = supervised.interrupted() {
            return Err(error);
        }

        if leader_exited {
            return Ok(());
        }

        if let Some(error) = supervised.expired() {
            return Err(error);
        }

        // Nothing to poll now that stdout is the operator's: just sleep to the next look.
        supervised.wait(None);
    }
}

/// Hand the child its secret on a pipe, then close it.
///
/// The write is bounded by the lease for the same reason the loop is. A child that never
/// reads -- stopped, wedged, or simply slower than the key is long -- fills the pipe
/// buffer, and a blocking `write_all` there hands it the power to keep this ceremony
/// running for as long as it likes. The pipe closes as this returns: a child reading to
/// EOF deadlocks against one left open.
fn deliver(supervised: &mut Supervised, bytes: &[u8]) -> Result<(), RunError> {
    let what = supervised.what().to_owned();
    let Some(pipe) = supervised.child().stdin.take() else {
        return Err(format!("{what} did not accept stdin").into());
    };
    nonblocking(pipe.as_raw_fd())?;
    supervised.write_all(pipe.as_raw_fd(), bytes)
}

fn run_local_openai_onboarding(
    staging: &str,
    provider_name: &str,
    endpoint: &str,
    api_key: bool,
    machine: Option<&str>,
    ceremony: &Ceremony<'_>,
) -> Result<(), String> {
    let provider_name = normalize_local_openai_name(provider_name)?;
    let endpoint = normalize_local_openai_endpoint(endpoint)?;
    let optional_key = if api_key {
        Some(read_api_key("local-openai")?)
    } else {
        None
    };
    validate_local_openai_endpoint(
        &endpoint,
        optional_key.as_deref(),
        machine,
        ceremony.deadline,
    )?;
    bank_local_openai_credential(staging, &provider_name, &endpoint, optional_key.as_deref())
}

fn normalize_local_openai_name(name: &str) -> Result<String, String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err("tightbeam onboard local-openai requires --name NAME".to_owned());
    }
    if trimmed == "opencode-go" {
        return Err("local-openai provider name opencode-go is reserved".to_owned());
    }
    if !trimmed
        .chars()
        .next()
        .is_some_and(|c| c.is_ascii_lowercase())
    {
        return Err(format!(
            "local-openai provider name must start with a lowercase letter, got: {trimmed}"
        ));
    }
    if !trimmed
        .chars()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
    {
        return Err(format!(
            "local-openai provider name must contain only lowercase letters, digits, and hyphens, got: {trimmed}"
        ));
    }
    Ok(trimmed.to_owned())
}

fn normalize_local_openai_endpoint(endpoint: &str) -> Result<String, String> {
    let trimmed = endpoint.trim();
    if trimmed.is_empty() {
        return Err("tightbeam onboard local-openai requires --endpoint URL".to_owned());
    }
    if !trimmed.starts_with("http://") && !trimmed.starts_with("https://") {
        return Err(format!(
            "local-openai endpoint must be an http(s) URL, got: {trimmed}"
        ));
    }
    Ok(trimmed.trim_end_matches('/').to_owned())
}

fn validate_local_openai_endpoint(
    endpoint: &str,
    api_key: Option<&str>,
    machine: Option<&str>,
    deadline: Instant,
) -> Result<(), String> {
    let host = machine.map(str::to_owned).unwrap_or_else(this_host);
    let endpoint = endpoint.to_owned();
    let api_key = api_key.map(str::to_owned);
    validation_before_deadline(
        deadline,
        "local-openai endpoint validation",
        move |remaining| {
            validate_local_openai_endpoint_with_timeout(
                &endpoint,
                api_key.as_deref(),
                &host,
                remaining,
            )
        },
    )
}

fn validate_local_openai_endpoint_with_timeout(
    endpoint: &str,
    api_key: Option<&str>,
    host: &str,
    timeout: Duration,
) -> Result<(), String> {
    let agent = validation_agent(timeout);
    let url = format!("{endpoint}/models");
    let mut request = agent.get(&url);
    if let Some(key) = api_key {
        request = request.set("authorization", &format!("Bearer {key}"));
    }
    match request.call() {
        Ok(response) => match response.into_string() {
            Ok(body) => parse_local_openai_models_body(&body),
            Err(error) => Err(format!(
                "the local-openai endpoint on {host} answered /models but its body could not be \
                 read: {error}. Nothing was banked -- the local-openai credential on {host} is \
                 unchanged."
            )),
        },
        Err(ureq::Error::Status(status, response)) => {
            let body = rejected_body_text(response.into_string(), api_key.unwrap_or(""));
            Err(format!(
                "the local-openai endpoint was rejected on {host}: HTTP {status} {body}. Nothing \
                 was banked -- the local-openai credential on {host} is unchanged."
            ))
        }
        Err(ureq::Error::Transport(error)) => Err(unvalidated_api_key(
            "local-openai",
            &error.to_string(),
            host,
        )),
    }
}

/// Fail closed unless the captured OpenAI `/models` shape carries at least one
/// non-empty model id. Pure so malformed, empty, and positive bodies pin without
/// a live HTTP server.
fn parse_local_openai_models_body(body: &str) -> Result<(), String> {
    let value: serde_json::Value = serde_json::from_str(body).map_err(|error| {
        format!(
            "the local-openai endpoint returned a /models response that is not valid JSON: {error}"
        )
    })?;
    if local_openai_model_ids(&value).is_empty() {
        Err(
            "the local-openai endpoint returned a /models response with no usable model id"
                .to_owned(),
        )
    } else {
        Ok(())
    }
}

fn local_openai_model_ids(value: &serde_json::Value) -> Vec<String> {
    let Some(items) = value.get("data").and_then(serde_json::Value::as_array) else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|item| {
            item.get("id")
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|id| !id.is_empty())
                .map(str::to_owned)
        })
        .collect()
}

fn bank_local_openai_credential(
    staging: &str,
    provider_name: &str,
    endpoint: &str,
    api_key: Option<&str>,
) -> Result<(), String> {
    let mut record = serde_json::json!({
        "name": provider_name,
        "type": "local-openai",
        "endpoint": endpoint
    });
    if let Some(key) = api_key {
        record["apiKey"] = serde_json::json!(key);
    }
    let path = std::path::Path::new(staging).join(format!("{provider_name}.json"));
    let bytes = serde_json::to_vec_pretty(&record)
        .map_err(|error| format!("could not encode the local-openai credential: {error}"))?;
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)
        .map_err(|error| {
            format!(
                "could not stage the local-openai credential at {}: {error}",
                path.display()
            )
        })?;
    file.write_all(&bytes).map_err(|error| {
        format!(
            "could not stage the local-openai credential at {}: {error}",
            path.display()
        )
    })
}

fn native_onboard_source(provider: &str, kind: &str) -> Option<&'static str> {
    (provider == "anthropic" && kind == "subscription").then_some("nativeCli")
}

fn run_provider_onboarding(
    provider: &str,
    staging: &str,
    ceremony: &Ceremony<'_>,
) -> Result<(), StageFailure> {
    match onboarding(provider) {
        Some(Onboarding::OpenAiLogin) => run_openai_onboarding(staging, ceremony),
        #[cfg(test)]
        Some(Onboarding::Fixture) => std::fs::write(
            std::path::Path::new(staging).join("fixture.json"),
            "fixture-provider-credential",
        )
        .map_err(|error| StageFailure::from(error.to_string())),
        _ => Err(format!("unsupported provider: {provider}").into()),
    }
}

/// The non-interactive credential ceremony: a key on stdin, one live validation
/// call, then the same staged install the subscription flows use.
///
/// The ORDER is the requirement, not an implementation detail -- validate, then
/// bank. Banking first would leave a host holding a credential nothing has shown
/// to work, and the next thing to discover it would be a turn failing as a model
/// error, which is exactly the masquerade the preflight exists to end.
fn run_api_key_onboarding(
    provider: &str,
    staging: &str,
    machine: Option<&str>,
    ceremony: &Ceremony<'_>,
) -> Result<(), String> {
    let key = read_api_key(provider)?;
    let implementation = onboarding(provider);
    let configured_model = if implementation == Some(Onboarding::OpenCodeGoKey) {
        optional_setting("TIGHTBEAM_DEFAULT_MODEL")
    } else {
        None
    };
    validate_api_key(
        provider,
        &key,
        machine,
        configured_model.as_deref(),
        ceremony.deadline,
    )?;
    match implementation {
        Some(Onboarding::OpenAiLogin) => bank_openai_api_key(staging, &key, ceremony),
        Some(Onboarding::AnthropicOAuth) => bank_anthropic_api_key(staging, &key),
        Some(Onboarding::CursorApiKey) => bank_cursor_api_key(staging, &key),
        Some(Onboarding::OpenCodeGoKey) => bank_opencode_go_api_key(staging, &key),
        #[cfg(test)]
        Some(Onboarding::Fixture) => {
            fs::write(std::path::Path::new(staging).join("fixture.json"), &key)
                .map_err(|error| error.to_string())
        }
        _ => Err(format!("unsupported provider: {provider}")),
    }
}

/// Read the key from stdin, and REFUSE a terminal.
///
/// Not a usability choice. A secret typed at a terminal is echoed into that
/// terminal's scrollback and, on most setups, into a scrollback file on disk --
/// a leak this ceremony would be CREATING, not merely permitting. Suppressing
/// the echo is possible but is a second, subtler thing to get right, and this
/// path is non-interactive by design anyway. So the terminal case is refused
/// with the exact command that works, which is also the form codex's own
/// `login --with-api-key` documents.
fn read_api_key(provider: &str) -> Result<String, String> {
    if unsafe { libc::isatty(libc::STDIN_FILENO) } == 1 {
        return Err(api_key_needs_a_pipe(provider));
    }
    read_api_key_from(&mut io::stdin())
}

fn read_api_key_from(reader: &mut impl io::Read) -> Result<String, String> {
    let mut raw = String::new();
    io::Read::read_to_string(reader, &mut raw)
        .map_err(|error| format!("could not read the API key from stdin: {error}"))?;
    let key = raw.trim().to_owned();
    if key.is_empty() {
        return Err("no API key arrived on stdin".to_owned());
    }
    Ok(key)
}

/// Split out so the sentence can be pinned by a test: `read_api_key` calls
/// `isatty` directly and a unit test cannot stub that, but the remedy it prints
/// is the whole value of the refusal. Same shape, and same reason, as
/// `unnamed_machine`.
fn api_key_needs_a_pipe(provider: &str) -> String {
    let kind = onboarding(provider);
    let variable = match kind {
        Some(Onboarding::CursorApiKey) => "CURSOR_API_KEY",
        Some(Onboarding::OpenAiLogin) => "OPENAI_API_KEY",
        Some(Onboarding::OpenCodeGoKey) => "OPENCODE_API_KEY",
        Some(Onboarding::NamedOpenAiEndpoint) => "LOCAL_OPENAI_API_KEY",
        _ => "ANTHROPIC_API_KEY",
    };
    let options = if kind == Some(Onboarding::NamedOpenAiEndpoint) {
        " --name NAME --endpoint URL"
    } else {
        ""
    };
    let command = format!("tightbeam onboard {provider}{options} --api-key");
    format!(
        "--api-key reads the key from stdin and will not read from a terminal, because a key \
         typed at a prompt ends up in your shell scrollback. Pipe it in instead, e.g.\n  \
         printenv {variable} | {command}"
    )
}

fn opencode_go_validation_request_id() -> String {
    let minted = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    format!("tightbeam-onboard-{}-{minted}", std::process::id())
}

fn opencode_go_validation_model(configured: Option<&str>) -> Result<&str, String> {
    match configured {
        Some(configured) => configured
            .strip_prefix("opencode-go/")
            .filter(|model| !model.is_empty())
            .ok_or_else(|| {
                format!(
                    "OpenCode Go API-key validation is unverified because the configured model \
                 selection {configured:?} is not an OpenCode Go model. No authenticated request \
                 was made and nothing was banked. Set TIGHTBEAM_DEFAULT_MODEL to an \
                 opencode-go/<model> selection and retry."
                )
            }),
        None => Err(
            "OpenCode Go API-key validation is unverified because no configured model selection \
             is available. No authenticated request was made and nothing was banked. Set \
             TIGHTBEAM_DEFAULT_MODEL to an opencode-go/<model> selection and retry."
                .to_owned(),
        ),
    }
}

fn opencode_go_validation_body(model: &str) -> serde_json::Value {
    serde_json::json!({
        "model": model,
        "input": [{
            "role": "user",
            "content": [{"type": "input_text", "text": "Reply with OK."}]
        }],
        "max_output_tokens": 16,
        "stream": false,
        "store": false
    })
}

/// One authenticated models call, made from THIS host, before anything is banked.
///
/// Made in-process with the HTTP client the CLI already carries, so the key never
/// reaches a command line -- not even a `curl` invocation this process would
/// spawn, which would put a billing credential in the process table.
///
/// Recorded 2026-07-28 against both original routes with deliberately invalid keys:
/// anthropic answers `x-api-key` with 401 "API key is invalid.", and openai
/// answers a bearer key with 401 `invalid_api_key`. The openai result is the
/// load-bearing one: a ChatGPT subscription token is refused from that same route
/// with 403 naming the missing scope `api.model.read`, so the route does
/// distinguish the two kinds. Recorded 2026-08-23 against OpenCode Go with a
/// valid key: a Pi-shaped Responses request for `gpt-5.6-luna` returned 200 and
/// Pi reported `stop_reason=stop`. The request floor of 16 output tokens is the
/// provider minimum that Pi applies itself.
fn validate_api_key(
    provider: &str,
    key: &str,
    machine: Option<&str>,
    configured_model: Option<&str>,
    deadline: Instant,
) -> Result<(), String> {
    let host = machine.map(str::to_owned).unwrap_or_else(this_host);
    let provider = provider.to_owned();
    let key = key.to_owned();
    let configured_model = configured_model.map(str::to_owned);
    validation_before_deadline(deadline, "API-key validation", move |remaining| {
        validate_api_key_with_timeout(
            &provider,
            &key,
            &host,
            configured_model.as_deref(),
            remaining,
        )
    })
}

fn validate_api_key_with_timeout(
    provider: &str,
    key: &str,
    host: &str,
    configured_model: Option<&str>,
    timeout: Duration,
) -> Result<(), String> {
    let agent = validation_agent(timeout);
    let response = match onboarding(provider) {
        Some(Onboarding::AnthropicOAuth) => agent
            .get(&crate::provider_endpoints::url(
                "https://api.anthropic.com/v1/models?limit=1",
            )?)
            .set("x-api-key", key)
            .set("anthropic-version", "2023-06-01")
            .call(),
        Some(Onboarding::OpenAiLogin) => agent
            .get(&crate::provider_endpoints::url(
                "https://api.openai.com/v1/models",
            )?)
            .set("authorization", &format!("Bearer {key}"))
            .call(),
        // Cursor documents /v0/me with HTTP Basic authentication: the API key
        // is the username and the password is empty. A rejected key still comes
        // back HTTP 401, handled by the shared Status(..) arm below exactly as
        // anthropic/openai are.
        Some(Onboarding::CursorApiKey) => {
            let (url, (name, value)) = cursor_api_key_probe(key);
            agent.get(url).set(name, &value).call()
        }
        Some(Onboarding::OpenCodeGoKey) => {
            let model = opencode_go_validation_model(configured_model)?;
            let request_id = opencode_go_validation_request_id();
            agent
                .post("https://opencode.ai/zen/go/v1/responses")
                .set("authorization", &format!("Bearer {key}"))
                .set("x-opencode-client", "pi")
                .set("x-opencode-session", &request_id)
                .set("x-client-request-id", &request_id)
                .set("content-type", "application/json")
                .send_string(&opencode_go_validation_body(model).to_string())
        }
        #[cfg(test)]
        Some(Onboarding::Fixture) => return Ok(()),
        _ => return Err(format!("unsupported provider: {provider}")),
    };

    match response {
        Ok(_response) => Ok(()),
        Err(ureq::Error::Status(status, response)) => {
            let body = match response.into_string() {
                Err(error) if error.kind() == io::ErrorKind::TimedOut => {
                    return Err(unvalidated_api_key(provider, &error.to_string(), host));
                }
                read => rejected_body_text(read, key),
            };
            Err(api_key_status_error(
                provider,
                configured_model,
                status,
                body.trim(),
                host,
            ))
        }
        Err(ureq::Error::Transport(error)) => {
            Err(unvalidated_api_key(provider, &error.to_string(), host))
        }
    }
}

fn api_key_status_error(
    provider: &str,
    configured_model: Option<&str>,
    status: u16,
    body: &str,
    host: &str,
) -> String {
    if onboarding(provider) == Some(Onboarding::OpenCodeGoKey) && status != 401 {
        let selection = configured_model.unwrap_or("<missing>");
        return format!(
            "OpenCode Go validation did not establish that the API key is invalid on {host}: \
             configured selection {selection:?} returned HTTP {status} {body}. This may be a \
             model or access rejection. Nothing was banked and the opencode-go credential on \
             {host} is unchanged."
        );
    }

    format!(
        "the {provider} API key was rejected on {host}: HTTP {status} {body}. Nothing was \
         banked -- the {provider} credential on {host} is unchanged."
    )
}

fn cursor_api_key_probe(key: &str) -> (&'static str, (&'static str, String)) {
    let credentials = base64::engine::general_purpose::STANDARD.encode(format!("{key}:"));
    (
        "https://api.cursor.com/v0/me",
        ("authorization", format!("Basic {credentials}")),
    )
}

/// Let codex write its own `auth.json`.
///
/// `codex login --with-api-key` reads the key from stdin (verified present in
/// codex-cli 0.145.0) and banks it in `CODEX_HOME` in whatever shape that version
/// of codex reads back. Writing that file ourselves would mean guessing at
/// `auth_mode`'s api-key spelling and at which fields codex requires -- a guess
/// that would rot the next time codex ships. The subscription leg already defers
/// to `codex login --device-auth` for exactly this reason.
///
/// Bounded by the same watchdog as every other ceremony child: a new path that
/// spawned an unbounded child would reopen the orphan leak the watchdog closed.
fn bank_openai_api_key(staging: &str, key: &str, ceremony: &Ceremony<'_>) -> Result<(), String> {
    let codex = harness_cli(ceremony.provider, ceremony)?;
    let mut command = ProcessCommand::new(&codex);
    command
        .args(["login", "--with-api-key"])
        .env("CODEX_HOME", staging)
        .stdin(Stdio::piped())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());

    let status = run_bounded(
        command,
        "codex login --with-api-key",
        ceremony.deadline,
        Some(key.as_bytes()),
    )?;

    codex_staged_a_credential(status, staging, "`codex login --with-api-key`")
}

/// The verdict on a codex leg: its exit status AND the file it was supposed to leave
/// behind, because for codex the first does not imply the second.
///
/// Measured against codex-cli 0.146.0: ctrl-c at the device-code prompt exits ZERO and
/// writes nothing. Cancelling is a normal exit for codex -- its own screen offers cancel
/// as the expected move -- so an exit code cannot distinguish "logged in" from "the
/// operator changed their mind". Trusting it staged an empty home, ran on to `finish`, and
/// let the GATEWAY be the first thing to notice: the operator's ctrl-c came back as
/// `device_auth_failed`, a message blaming the device authorization for something they
/// did deliberately. The same misattribution "not captured" used to make on the anthropic
/// side, which is what that leg's refusal reasons exist to prevent.
///
/// The anthropic leg has never had this hole because it validates what it captured before
/// staging it. This is the same check on the same axis. It reads a file rather than making
/// a live call because for openai the credential is codex's to write and ours only to hand
/// on -- so the question here is not "does this credential work" but "is there one".
///
/// The filename is DUPLICATED, not shared, and that is worth knowing before someone
/// changes it. The gateway installs from `auth.json` in the staging directory by writing
/// that literal out twice -- credentials.ex:734 for a local install and :796, reached from
/// :762, for an ssh one -- and neither is reachable from here: `staged_path/2` is `defp`.
/// So this is a third copy of a name three places already hardcode, and the only thing
/// keeping them honest is that they agree. Making it one fact is a real change with its
/// own review, not a comment.
fn codex_staged_a_credential(status: ExitStatus, staging: &str, what: &str) -> Result<(), String> {
    if !status.success() {
        return Err(format!("{what} failed: {status}"));
    }

    let path = std::path::Path::new(staging).join("auth.json");
    let staged = match fs::metadata(&path) {
        Ok(metadata) if metadata.len() > 0 => return Ok(()),
        Ok(_) => "left an empty credential file".to_owned(),
        Err(error) if error.kind() == io::ErrorKind::NotFound => "wrote no credential".to_owned(),
        Err(error) => format!("left a credential this host cannot read ({error})"),
    };

    // Named as the LIKELY cause, not the cause. A cancelled login and a codex that failed
    // while exiting zero are indistinguishable from here, and inventing a way to tell them
    // apart would mean guessing at codex's exit codes -- the thing that produced this bug.
    Err(format!(
        "{what} reported success but {staged} at {}. codex exits zero when a device-code \
         login is cancelled, so the likely cause is that the login was interrupted or \
         declined; a codex failure that also exits zero looks the same from here. Nothing \
         was banked -- the openai credential on this host is unchanged. Re-run the ceremony.",
        path.display()
    ))
}

/// Claude has no equivalent CLI affordance -- it takes its credential from the
/// environment -- so the key is staged directly, under the same filename the
/// subscription ceremony stages, at the same 0600. Everything downstream (the
/// install, the metadata, the home reconcile) is then identical between the two
/// kinds; only the recorded kind differs.
fn bank_anthropic_api_key(staging: &str, key: &str) -> Result<(), String> {
    let path = std::path::Path::new(staging).join(".credentials.json");
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)
        .map_err(|error| format!("could not stage the API key at {}: {error}", path.display()))?;
    file.write_all(key.as_bytes())
        .map_err(|error| format!("could not stage the API key at {}: {error}", path.display()))
}

/// Cursor, like anthropic, has no CLI login affordance a headless host can drive
/// -- cursor-agent takes its key ONLY from the CURSOR_API_KEY environment
/// variable -- so the validated key is staged directly, at 0600, under the
/// `api-key` name the gateway's cursor install reads (credentials.ex
/// `staged_path(:cursor, _)`). The bytes are the bare key; the harness injects
/// them as CURSOR_API_KEY at spawn, so nothing downstream links this into a home.
fn bank_cursor_api_key(staging: &str, key: &str) -> Result<(), String> {
    let path = std::path::Path::new(staging).join("api-key");
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)
        .map_err(|error| format!("could not stage the API key at {}: {error}", path.display()))?;
    file.write_all(key.as_bytes())
        .map_err(|error| format!("could not stage the API key at {}: {error}", path.display()))
}

/// Pi reads OpenCode Go credentials from its native `auth.json` provider map.
/// The key is serialized directly into the file; it never reaches a child
/// process, an argument, or an environment variable.
fn bank_opencode_go_api_key(staging: &str, key: &str) -> Result<(), String> {
    let path = std::path::Path::new(staging).join("auth.json");
    let bytes = serde_json::to_vec(&serde_json::json!({
        "opencode-go": {"type": "api_key", "key": key}
    }))
    .map_err(|error| format!("could not encode the Pi credential: {error}"))?;
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)
        .map_err(|error| format!("could not stage the API key at {}: {error}", path.display()))?;
    file.write_all(&bytes)
        .map_err(|error| format!("could not stage the API key at {}: {error}", path.display()))
}

/// The vendor binary a provider's ceremony invokes, checked to be reachable first.
///
/// Both legs used to discover this the hard way. openai exec'd `codex` and surfaced the
/// raw `No such file or directory (os error 2)`, naming nothing. anthropic ran `claude`
/// under script(1), which on linux exits 0 regardless of its child, so a missing claude
/// produced an empty transcript and the message blamed token parsing for a
/// `command not found` that had leaked past incidentally.
///
/// The NAME comes from the harness projection's `cli_binary`, the same field
/// assimilate's probe uses, so a renamed vendor binary follows the catalog rather than
/// this file. The existing lease authorizes the ceremony. A live descriptor
/// selects the executable, and the packaged recipe supplies the legacy fallback.
fn harness_cli(provider: &str, ceremony: &Ceremony<'_>) -> Result<String, String> {
    let packaged = harnesses::packaged_provider(provider)
        .ok_or_else(|| format!("unsupported provider: {provider}"))?;
    let catalog = (ceremony.load_harnesses)(ceremony.endpoint, ceremony.deadline)?;
    let selected = harnesses::onboarding_harness(packaged, catalog.as_ref())?;
    let binary = &selected.cli_binary;
    let search_path = search_path();
    require_on_path(
        binary,
        &search_path,
        &preflight::missing_harness_cli(binary, &selected.wire_name, &this_host(), &search_path),
    )?;
    Ok(binary.clone())
}

/// The search path is passed in rather than read here, so the check is exercisable
/// without mutating the process environment -- and so a test cannot pass merely because
/// the developer's own machine happens to have the vendor CLI installed.
fn require_on_path(binary: &str, search_path: &str, absent: &str) -> Result<(), String> {
    match preflight::on_path(binary, search_path) {
        Some(_) => Ok(()),
        None => Err(absent.to_owned()),
    }
}

fn ceremony_warning(message: std::fmt::Arguments<'_>) {
    drop(writeln!(io::stderr().lock(), "{message}"));
}

fn io_diagnostic(error: &io::Error) -> String {
    let kind = error.kind();
    let safe = match error.raw_os_error() {
        Some(errno) => io::Error::from_raw_os_error(errno),
        None => io::Error::from(kind),
    };
    format!("{kind:?}: {safe}")
}

fn report_cleanup<T>(result: io::Result<T>, operation: &str, absent_is_ok: bool) {
    if let Err(error) = result
        && !(absent_is_ok && error.kind() == io::ErrorKind::NotFound)
    {
        ceremony_warning(format_args!(
            "Could not {operation} ({})",
            io_diagnostic(&error)
        ));
    }
}

fn optional_setting(name: &str) -> Option<String> {
    match std::env::var(name) {
        Ok(value) => Some(value),
        Err(std::env::VarError::NotPresent) => None,
        Err(std::env::VarError::NotUnicode(_)) => {
            ceremony_warning(format_args!(
                "Could not read {name} (NotUnicode): value is not valid Unicode"
            ));
            None
        }
    }
}

fn search_path() -> String {
    optional_setting("PATH").unwrap_or_default()
}

/// This machine, for a message an operator reads. Not the registered host name -- the
/// refusal is about a PATH on the box in front of them, so its own idea of its name is
/// the useful one.
fn this_host() -> String {
    let output = match ProcessCommand::new("uname").arg("-n").output() {
        Ok(output) if output.status.success() => Some(output),
        Ok(output) => {
            ceremony_warning(format_args!(
                "Host name lookup failed (exit): {}",
                output.status
            ));
            None
        }
        Err(error) => {
            ceremony_warning(format_args!(
                "Host name lookup failed ({})",
                io_diagnostic(&error)
            ));
            None
        }
    };
    output
        .map(|output| String::from_utf8_lossy(&output.stdout).trim().to_owned())
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "this machine".to_owned())
}

/// Milliseconds since the epoch, for stamping when a deliverable was minted.
fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as i64)
        .unwrap_or(0)
}

fn wake_id_of(reply: &serde_json::Value) -> Option<String> {
    reply
        .get("wakeId")
        .and_then(serde_json::Value::as_str)
        .map(str::to_owned)
}

/// Surface a sign-in deliverable the operator cannot see on the ceremony's terminal, through
/// three delivery channels: the operator WAKE (the durable substrate
/// row AND the notification, in one), a 0600 local delivery FILE, and a machine-readable
/// STRUCTURED line on stdout. Every channel is best-effort and LOUD on failure -- a delivery
/// that cannot be waked or filed says so rather than vanishing.
fn emit_delivery(ceremony: &Ceremony<'_>, deliverable: &Deliverable, ttl: Option<Duration>) {
    let machine = ceremony
        .machine
        .map(str::to_owned)
        .unwrap_or_else(this_host);
    let minted = now_ms();
    let expires = ttl.map(|ttl| minted + ttl.as_millis() as i64);

    // 1. Operator wake: the durable row carrying the code text, target, and timestamps.
    let notified = notify_operator(ceremony, deliverable, &machine);

    // 2. Local durable copy (0600): a file a courier can read even if the wake never sent.
    let file_json = onboard_emit::delivery_file_json(
        ceremony.provider,
        &machine,
        deliverable,
        minted,
        expires,
        &notified,
    );
    let file_path = write_delivery_file(ceremony.provider, minted, &file_json);

    // 3. Structured stdout: the machine-readable line, pointing at the wake and the file.
    let wake_id = match &notified {
        Notified::Waked { wake_id, .. } => wake_id.as_deref(),
        Notified::NotNotified { .. } => None,
    };
    let line = onboard_emit::structured_line(
        ceremony.provider,
        &machine,
        deliverable,
        wake_id,
        file_path.as_deref(),
    );
    println!("{line}");
}

/// Wake the owner user with the sign-in prompt -- the durable substrate row AND the
/// notification in one. Split from `emit_delivery` so the branch logic (owner present ->
/// wake; owner absent or send failed -> a LOUD `NotNotified` with the reason) is testable
/// with a fake sender, without the file and stdout side effects.
fn notify_operator(ceremony: &Ceremony<'_>, deliverable: &Deliverable, machine: &str) -> Notified {
    let Some(owner) = ceremony.owner_user_id.as_deref() else {
        eprintln!(
            "onboarding delivery: no owner to notify -- the gateway did not name an ownerUserId \
             (an older gateway, or a caller with no owner). The URL+code are in the delivery file \
             and structured output below."
        );
        return Notified::NotNotified {
            reason: "gateway did not supply ownerUserId".to_owned(),
        };
    };

    let prompt = onboard_emit::operator_prompt(ceremony.provider, machine, deliverable);
    let request = dispatch::build_operator_wake_request(ceremony.identity, owner, &prompt);
    // Bound the wake to the SAME lease the child runs under. This send is synchronous inside
    // emit_delivery, reached from tee_pump mid-poll: an unbounded send to a hung gateway would
    // outlive the ceremony deadline -- the notification defeating the very lease the watchdog
    // enforces. Some(deadline) routes through send_to_with_deadline's lease::until, so a hang
    // expires loudly here and falls through to the still-written file + stdout channels below.
    match (ceremony.send)(ceremony.endpoint, &request, Some(ceremony.deadline)) {
        Ok(reply) => Notified::Waked {
            user_id: owner.to_owned(),
            wake_id: reply.as_ref().and_then(wake_id_of),
        },
        Err(error) => {
            eprintln!(
                "onboarding delivery: could NOT wake the operator ({owner}): {error}. The \
                 URL+code are in the delivery file and structured output below."
            );
            Notified::NotNotified {
                reason: format!("wake failed: {error}"),
            }
        }
    }
}

/// Write the 0600 delivery file into the CURRENT DIRECTORY -- the session workdir for an
/// agent-run ceremony (durable artifact space), the invoker's directory for a user run.
/// Never /tmp, never home by construction: it lands where the operator invoked onboard.
/// Best-effort: a write failure is loud but does not fail the ceremony, since the wake and
/// stdout still carry the deliverable. Returns the path written, for the structured line.
fn write_delivery_file(provider: &str, minted_ms: i64, contents: &str) -> Option<String> {
    let name = format!("onboard-delivery-{provider}-{minted_ms}.json");
    let path = std::env::current_dir()
        .unwrap_or_else(|_| PathBuf::from("."))
        .join(&name);
    // create_new (O_CREAT|O_EXCL): on Unix the mode argument is honored ONLY when the file is
    // created, so a create+truncate of an existing name would keep that file's old, possibly
    // world-readable mode. Refusing to reuse a name makes a non-0600 delivery file
    // unrepresentable -- a name collision (two deliveries in the same millisecond into one cwd)
    // becomes the loud named failure below, never a silent 0644.
    let open = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path);
    match open.and_then(|mut file| file.write_all(contents.as_bytes())) {
        Ok(()) => Some(path.to_string_lossy().into_owned()),
        Err(error) => {
            eprintln!(
                "onboarding delivery: could not write the delivery file {}: {error}",
                path.display()
            );
            None
        }
    }
}

/// codex's device code appears on stdout the instant it is minted, then codex POLLS for up to
/// fifteen minutes for the operator to approve in a browser. The operator therefore needs the
/// code BEFORE codex exits -- so this TEES stdout: the supervise drive forwards every byte to
/// the real terminal (passthrough preserved for an operator who IS watching) while buffering
/// it, and the moment the URL+code parse out it emits the delivery mid-run. This is not the
/// old scrape it superseded: that echoed to an operator who could already see the screen;
/// this delivers to one who cannot.
///
/// The tee is done SINGLE-THREADED inside a custom drive (`attend_teed`) that mirrors
/// `attend`'s exit/interrupt/expire loop exactly and reads the same `Supervised` predicates,
/// so the INTERRUPTED classification and lease watchdog are preserved. `attend` itself is
/// untouched for every other ceremony.
fn run_openai_onboarding(staging: &str, ceremony: &Ceremony<'_>) -> Result<(), StageFailure> {
    let codex = harness_cli(ceremony.provider, ceremony).map_err(StageFailure::from)?;
    let mut command = ProcessCommand::new(&codex);
    command
        .args(["login", "--device-auth"])
        .env("CODEX_HOME", staging)
        .stdin(Stdio::inherit())
        .stderr(Stdio::inherit());

    let mut emitted = false;
    let mut buffer = Vec::<u8>::new();

    let outcome = supervise_teed(command, ceremony, &mut emitted, &mut buffer);

    // Miss path: codex produced a sign-in block we could not parse (a format drift), and it
    // was not an operator cancel. Record the raw teed tail so the deliverable is never
    // invisible -- loud degradation, exactly as ruled.
    // The fallback must NOT gate on codex's vendor wording ("device", "one-time code"): the
    // drift it exists to survive is precisely a change to that wording, so gating on it
    // reintroduces the silent-loss class this work item removes. Any non-empty output we
    // failed to parse into a code, that was not an operator cancel, earns the raw tail;
    // raw_tail's own trim guards the whitespace-only case.
    let interrupted = matches!(&outcome, Err(error) if error.is_interrupted());
    if !emitted && !interrupted {
        let text = String::from_utf8_lossy(&buffer);
        let tail = onboard_emit::raw_tail(&text, 4096);
        if !tail.is_empty() {
            emit_delivery(ceremony, &Deliverable::RawTail { tail }, None);
        }
    }

    let status = outcome.map_err(StageFailure::from)?;
    codex_staged_a_credential(status, staging, "OpenAI device-code onboarding")
        .map_err(StageFailure::from)
}

/// Spawn a device-auth child with its stdout TEED, and drive it under the lease with
/// `attend_teed`. Forces the two things the tee needs and nothing provider-specific: a piped
/// stdout, and the child's own process group (setpgid, so the lease watchdog can terminate the
/// whole ceremony group -- the same setup `run_bounded_inner` does, replicated because the tee
/// needs a custom `supervise` drive rather than the shared `attend`-only one). The caller
/// configures everything else (program, args, env, stdin, stderr).
///
/// Extracted from `run_openai_onboarding` for one reason: so the teed drive -- the piped
/// stdout flowing through `attend_teed`/`tee_pump` into `emit_delivery` mid-run -- is
/// exercisable against a stub child. Production points it at codex; the tests point it at a
/// `/bin/sh` stub that replays a real device-auth capture.
fn supervise_teed(
    mut command: ProcessCommand,
    ceremony: &Ceremony<'_>,
    emitted: &mut bool,
    buffer: &mut Vec<u8>,
) -> Result<ExitStatus, RunError> {
    command.stdout(Stdio::piped());
    unsafe {
        command.pre_exec(|| {
            if libc::setpgid(0, 0) == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }

    supervise(
        command,
        if ceremony.provider == "anthropic" {
            "Claude subscription login"
        } else {
            "codex device-code login"
        },
        ceremony.deadline,
        |supervised| attend_teed(supervised, ceremony, emitted, buffer),
    )
    .map(|(_, status)| status)
}

/// `attend` with a teed stdout. Identical job-control and loop to `attend` -- setpgid, the
/// terminal handoff, the SIGCONT, then the exact `exited?`/`interrupted?`/`leader_exited`/
/// `expired?`/`wait` ordering -- with one addition: the piped stdout is drained each pass
/// (and once more at exit) so the URL+code reach the operator while codex still polls. No
/// stdin secret is delivered; codex reads none for device-auth.
fn attend_teed(
    supervised: &mut Supervised,
    ceremony: &Ceremony<'_>,
    emitted: &mut bool,
    buffer: &mut Vec<u8>,
) -> Result<(), RunError> {
    let pgid = supervised.pgid();
    unsafe {
        libc::setpgid(pgid, pgid);
    }

    let _terminal = TerminalHandoff::to(pgid);

    unsafe {
        libc::killpg(pgid, libc::SIGCONT);
    }

    // Take the piped stdout and make it non-blocking, so draining it never wedges the loop
    // that also has to notice the lease expiring. A child whose stdout cannot be made
    // non-blocking is left to the loop (it just gets no passthrough), not failed.
    let mut piped = supervised.child().stdout.take();
    if let Some(out) = piped.as_ref()
        && let Err(reason) = nonblocking(out.as_raw_fd())
    {
        ceremony_warning(format_args!(
            "Could not configure onboarding output pipe (fcntl): {reason}"
        ));
    }

    loop {
        if let Some(out) = piped.as_mut() {
            tee_pump(out, ceremony, emitted, buffer);
        }

        let leader_exited = supervised.exited()?;

        if let Some(error) = supervised.interrupted() {
            return Err(error);
        }

        if leader_exited {
            // A last drain: the bytes that carried the code may have landed between the final
            // pump and the exit.
            if let Some(out) = piped.as_mut() {
                tee_pump(out, ceremony, emitted, buffer);
            }
            return Ok(());
        }

        if let Some(error) = supervised.expired() {
            return Err(error);
        }

        supervised.wait(None);
    }
}

/// Drain whatever is readable from the teed stdout right now (non-blocking): forward it to the
/// real stdout for passthrough, buffer it, and on the FIRST pass where the URL+code parse out,
/// emit the delivery. Returns when the pipe would block, is exhausted, or ends.
fn tee_pump(
    out: &mut ChildStdout,
    ceremony: &Ceremony<'_>,
    emitted: &mut bool,
    buffer: &mut Vec<u8>,
) {
    let mut chunk = [0u8; 4096];
    let mut stdout = io::stdout();
    loop {
        match out.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                report_cleanup(
                    stdout.write_all(&chunk[..n]),
                    "forward onboarding output",
                    false,
                );
                report_cleanup(stdout.flush(), "flush onboarding output", false);
                buffer.extend_from_slice(&chunk[..n]);
                // The code sits in the first few hundred bytes; a generous cap bounds memory
                // without ever dropping it.
                if buffer.len() > 64 * 1024 {
                    let overflow = buffer.len() - 64 * 1024;
                    buffer.drain(..overflow);
                }
                if !*emitted {
                    let output = String::from_utf8_lossy(buffer);
                    let (deliverable, timeout) = if ceremony.provider == "anthropic" {
                        (onboard_emit::extract_claude_sign_in(&output), None)
                    } else {
                        (
                            onboard_emit::extract_codex_device(&output),
                            Some(Duration::from_secs(15 * 60)),
                        )
                    };
                    if let Some(deliverable) = deliverable {
                        emit_delivery(ceremony, &deliverable, timeout);
                        *emitted = true;
                    }
                }
            }
            Err(ref error) if error.kind() == io::ErrorKind::WouldBlock => break,
            Err(ref error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => {
                ceremony_warning(format_args!(
                    "Onboarding output read failed ({})",
                    io_diagnostic(&error)
                ));
                break;
            }
        }
    }
}

/// Claude handles the browser exchange and writes its own login in the staged home.
fn run_anthropic_onboarding(
    claude: &Path,
    staging: &str,
    ceremony: &Ceremony<'_>,
) -> Result<(), StageFailure> {
    let mut command = ProcessCommand::new(claude);
    command
        .args(["auth", "login", "--claudeai"])
        .env("CLAUDE_CONFIG_DIR", staging)
        .env_remove("ANTHROPIC_API_KEY")
        .env_remove("ANTHROPIC_AUTH_TOKEN")
        .env_remove("CLAUDE_CODE_OAUTH_TOKEN")
        .env_remove("CLAUDE_CODE_OAUTH_REFRESH_TOKEN")
        .env_remove("CLAUDE_CODE_OAUTH_SCOPES")
        .stdin(Stdio::inherit())
        .stderr(Stdio::inherit());

    let mut emitted = false;
    let mut buffer = Vec::new();
    let status =
        supervise_teed(command, ceremony, &mut emitted, &mut buffer).map_err(StageFailure::from)?;
    // Finish validates and publishes the prepared home. On macOS, successful
    // native sign-in may have written a Keychain entry instead of a file.
    if status.success() {
        Ok(())
    } else {
        Err(format!("Claude subscription login failed: {status}").into())
    }
}

fn validation_agent(timeout: Duration) -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout(timeout)
        .timeout_connect(timeout)
        .build()
}

fn validation_before_deadline<F>(deadline: Instant, what: &str, work: F) -> Result<(), String>
where
    F: FnOnce(Duration) -> Result<(), String> + Send + 'static,
{
    crate::lease::until(deadline, work).map_err(|()| validation_expired(what))?
}

fn validation_expired(what: &str) -> String {
    format!("{what} refused because the onboarding lease expired; nothing was banked")
}

fn unvalidated_api_key(provider: &str, error: &str, host: &str) -> String {
    format!(
        "could not reach {provider} from {host} to validate the API key: {error}. Nothing \
         was banked -- the {provider} credential on {host} is unchanged."
    )
}

/// A rejected response body is the provider's own account of the refusal, so the
/// operator sees it. It answers a request that carried a secret, though, and some
/// providers echo the presented key or a prefix of it; those runs are masked. A
/// body that could not be read says why instead of standing in a placeholder.
fn rejected_body_text(read: io::Result<String>, secret: &str) -> String {
    match read {
        Ok(body) => presented_secret_redacted(body.trim(), secret),
        Err(error) => format!("<unreadable response body: {error}>"),
    }
}

/// Masks every run of at least eight characters (or the whole secret, when it is
/// shorter) that matches the start of `secret`.
fn presented_secret_redacted(text: &str, secret: &str) -> String {
    const MIN_ECHO: usize = 8;
    let secret = secret.trim();
    if secret.is_empty() {
        return text.to_owned();
    }
    let threshold = MIN_ECHO.min(secret.len());
    let (bytes, key) = (text.as_bytes(), secret.as_bytes());
    let mut redacted = String::with_capacity(text.len());
    let mut cursor = 0;
    while cursor < bytes.len() {
        let mut matched = bytes[cursor..]
            .iter()
            .zip(key)
            .take_while(|(a, b)| a == b)
            .count();
        while !text.is_char_boundary(cursor + matched) {
            matched -= 1;
        }
        if matched >= threshold {
            redacted.push_str("[REDACTED:presented_secret]");
            cursor += matched;
        } else {
            let ch = text[cursor..]
                .chars()
                .next()
                .expect("cursor is inside text");
            redacted.push(ch);
            cursor += ch.len_utf8();
        }
    }
    redacted
}

fn validate_harnesses(harnesses: &[String], catalog: &HarnessCatalog) -> Result<(), String> {
    for harness in harnesses {
        catalog.validate_satellite(harness)?;
    }
    Ok(())
}

/// What a reader thread got from one child pipe. A read that failed keeps the
/// bytes it had and the error, so the output is never presented as complete.
struct PipeOutput {
    stream: &'static str,
    text: String,
    read_error: Option<String>,
}

impl PipeOutput {
    fn partial_note(&self) -> String {
        match &self.read_error {
            Some(error) => format!(
                "; {} is partial: reading it failed after {} bytes: {error}",
                self.stream,
                self.text.len()
            ),
            None => String::new(),
        }
    }
}

fn drain_pipe(pipe: &mut impl Read) -> (Vec<u8>, Option<io::Error>) {
    let mut bytes = Vec::new();
    let error = pipe.read_to_end(&mut bytes).err();
    (bytes, error)
}

fn joined_pipe(
    reader: thread::JoinHandle<(Vec<u8>, Option<io::Error>)>,
    stream: &'static str,
) -> PipeOutput {
    match reader.join() {
        Ok((bytes, error)) => PipeOutput {
            stream,
            text: String::from_utf8_lossy(&bytes).into_owned(),
            read_error: error.map(|error| error.to_string()),
        },
        Err(_) => PipeOutput {
            stream,
            text: String::new(),
            read_error: Some("the reader thread panicked".to_owned()),
        },
    }
}

#[derive(Debug)]
struct ExecFailure {
    message: String,
    stdout: String,
    stderr: String,
    status: Option<i32>,
    timed_out: bool,
}

const REMOTE_COMMAND_TIMEOUT: Duration = Duration::from_secs(120);
const DARWIN_AARCH64_TARGET: &str = "aarch64-apple-darwin";
const LINUX_X86_64_TARGET: &str = "x86_64-unknown-linux-gnu";
const RELEASE_REPOSITORY: &str = "clickety-clacks/tightbeam";
const RELEASE_ASSET_BASE_URL: &str = "https://github.com/clickety-clacks/tightbeam";
const MAX_RELEASE_ASSET_BYTES: usize = 256 * 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
struct ReleaseIdentity {
    version: String,
    tag: String,
    commit: String,
}

trait ReleaseAssetFetcher {
    fn fetch(&mut self, tag: &str, name: &str) -> Result<Vec<u8>, String>;
}

struct HttpReleaseAssetFetcher {
    base_url: String,
}

impl HttpReleaseAssetFetcher {
    fn github() -> Self {
        Self {
            base_url: RELEASE_ASSET_BASE_URL.to_owned(),
        }
    }

    #[cfg(test)]
    fn at(base_url: impl Into<String>) -> Self {
        Self {
            base_url: base_url.into(),
        }
    }
}

impl ReleaseAssetFetcher for HttpReleaseAssetFetcher {
    fn fetch(&mut self, tag: &str, name: &str) -> Result<Vec<u8>, String> {
        let url = format!(
            "{}/releases/download/{}/{}",
            self.base_url.trim_end_matches('/'),
            url_path_segment(tag),
            name
        );
        let response = ureq::get(&url)
            .set(
                "User-Agent",
                concat!("tightbeam/", env!("CARGO_PKG_VERSION")),
            )
            .set("Accept", "application/octet-stream")
            .call()
            .map_err(|error| format!("release asset request failed ({name}): {error}"))?;
        let mut bytes = Vec::new();
        response
            .into_reader()
            .take((MAX_RELEASE_ASSET_BYTES + 1) as u64)
            .read_to_end(&mut bytes)
            .map_err(|error| format!("release asset read failed ({name}): {error}"))?;
        if bytes.len() > MAX_RELEASE_ASSET_BYTES {
            return Err(format!(
                "release asset exceeds the {} MiB safety limit: {name}",
                MAX_RELEASE_ASSET_BYTES / (1024 * 1024)
            ));
        }
        Ok(bytes)
    }
}

fn url_path_segment(value: &str) -> String {
    value
        .bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                char::from(byte).to_string()
            }
            _ => format!("%{byte:02X}"),
        })
        .collect()
}

fn release_version(tag: &str) -> Result<&str, String> {
    let without_prefix = tag
        .strip_prefix('v')
        .ok_or_else(|| format!("release tag is not versioned: {tag}"))?;
    let (version, build) = without_prefix
        .split_once('+')
        .ok_or_else(|| format!("release tag has no build number: {tag}"))?;
    if {
        build.is_empty()
            || !build.bytes().all(|byte| byte.is_ascii_digit())
            || (build.len() > 1 && build.starts_with('0'))
    } {
        return Err(format!("release tag has an invalid build suffix: {tag}"));
    }
    let mut components = version.split('.');
    let valid = (0..3).all(|_| {
        components
            .next()
            .is_some_and(|component| valid_numeric_identifier(component))
    });
    if !valid || components.next().is_some() {
        return Err(format!("release tag has an invalid version: {tag}"));
    }
    Ok(version)
}

fn parse_local_release_identity(bytes: &[u8]) -> Result<ReleaseIdentity, String> {
    let value: serde_json::Value = serde_json::from_slice(bytes)
        .map_err(|error| format!("local release provenance is invalid JSON: {error}"))?;
    let Some(object) = value.as_object() else {
        return Err("local release provenance is not an object".to_owned());
    };
    if object.get("format").and_then(serde_json::Value::as_str)
        != Some("tightbeam-release-provenance/v1")
        || object.get("repository").and_then(serde_json::Value::as_str) != Some(RELEASE_REPOSITORY)
    {
        return Err(
            "local release provenance names an unsupported repository or format".to_owned(),
        );
    }
    let tag = object
        .get("tag")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "local release provenance has no tag".to_owned())?;
    let version = release_version(tag)?.to_owned();
    if version != env!("CARGO_PKG_VERSION") {
        return Err(format!(
            "local release provenance version {version} does not match this CLI {}",
            env!("CARGO_PKG_VERSION")
        ));
    }
    let commit = object
        .get("commit")
        .and_then(serde_json::Value::as_str)
        .filter(|commit| {
            commit.len() == 40
                && commit
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        })
        .ok_or_else(|| "local release provenance has no full lowercase Git commit".to_owned())?;
    Ok(ReleaseIdentity {
        version,
        tag: tag.to_owned(),
        commit: commit.to_owned(),
    })
}

fn current_release_identity(io: &dyn CeremonyIo) -> Result<ReleaseIdentity, String> {
    let executable = io.current_exe()?;
    let package_root = executable
        .parent()
        .and_then(Path::parent)
        .ok_or_else(|| "current CLI is not inside a packaged Tightbeam root".to_owned())?;
    let provenance = package_root.join("release-provenance.json");
    let metadata = fs::symlink_metadata(&provenance)
        .map_err(|error| format!("cannot read local release provenance: {error}"))?;
    if metadata.file_type().is_symlink() || !metadata.is_file() {
        return Err("local release provenance is not a regular file".to_owned());
    }
    let bytes = fs::read(&provenance)
        .map_err(|error| format!("cannot read local release provenance: {error}"))?;
    parse_local_release_identity(&bytes)
}

#[derive(Debug)]
struct TemporaryFile {
    path: PathBuf,
}

impl TemporaryFile {
    fn create(prefix: &str, suffix: &str, bytes: &[u8]) -> Result<Self, String> {
        for attempt in 0..8 {
            let nonce = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "{prefix}-{}-{nonce}-{attempt}{suffix}",
                std::process::id()
            ));
            let opened = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path);
            let mut file = match opened {
                Ok(file) => file,
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => {
                    return Err(format!("cannot create temporary release file: {error}"));
                }
            };
            if let Err(error) = file.write_all(bytes) {
                report_cleanup(
                    fs::remove_file(&path),
                    "remove temporary release file",
                    true,
                );
                return Err(format!("cannot write temporary release file: {error}"));
            }
            return Ok(Self { path });
        }
        Err("cannot allocate a unique temporary release file".to_owned())
    }
}

impl Drop for TemporaryFile {
    fn drop(&mut self) {
        report_cleanup(
            fs::remove_file(&self.path),
            "remove temporary release file",
            true,
        );
    }
}

#[derive(Debug)]
struct VerifiedDarwinCli {
    executable: TemporaryFile,
    harklight_agent: Option<TemporaryFile>,
    version: String,
    tag: String,
    commit: String,
    package_name: String,
    sha256: String,
}

fn release_package_name(identity: &ReleaseIdentity) -> String {
    format!(
        "tightbeam-{}-darwin-aarch64-{}.tgz",
        identity.version,
        &identity.commit[..7]
    )
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut hex = String::with_capacity(64);
    for byte in digest {
        hex.push_str(&format!("{byte:02x}"));
    }
    hex
}

fn fetch_verified_darwin_cli(
    fetcher: &mut dyn ReleaseAssetFetcher,
    identity: &ReleaseIdentity,
) -> Result<VerifiedDarwinCli, String> {
    let package_name = release_package_name(identity);
    let provenance_bytes = fetcher.fetch(&identity.tag, "release-provenance.json")?;
    validate_published_release(&provenance_bytes, identity, &package_name)?;
    let checksums = fetcher.fetch(&identity.tag, "SHA256SUMS")?;
    let expected_package_sha = checksum_for_asset(&checksums, &package_name)?;
    let archive_bytes = fetcher.fetch(&identity.tag, &package_name)?;
    if archive_bytes.len() > MAX_RELEASE_ASSET_BYTES {
        return Err(format!(
            "release asset exceeds the safety limit: {package_name}"
        ));
    }
    let archive_sha = sha256_hex(&archive_bytes);
    if archive_sha != expected_package_sha {
        return Err(format!(
            "Darwin package SHA-256 mismatch for {package_name}: expected {expected_package_sha}, got {archive_sha}"
        ));
    }

    let archive = TemporaryFile::create("tightbeam-darwin-release", ".tgz", &archive_bytes)?;
    validate_archive_listing(&archive.path)?;
    let package_manifest = archive_member(&archive.path, "tightbeam/package.json")?;
    validate_darwin_package_manifest(&package_manifest, identity)?;
    let embedded_provenance = archive_member(&archive.path, "tightbeam/release-provenance.json")?;
    let embedded_identity = parse_local_release_identity(&embedded_provenance)?;
    if &embedded_identity != identity {
        return Err("Darwin package provenance does not match the selected release".to_owned());
    }
    let executable_bytes = archive_member(&archive.path, "tightbeam/bin/tightbeam")?;
    if executable_bytes.is_empty() {
        return Err("Darwin package contains an empty CLI executable".to_owned());
    }
    let sha256 = sha256_hex(&executable_bytes);
    let executable = TemporaryFile::create("tightbeam-darwin-cli", "", &executable_bytes)?;
    let harklight_agent = if crate::harklight_agent::BUNDLED {
        let bytes = archive_member(&archive.path, "tightbeam/libexec/harklight-agent")?;
        Some(TemporaryFile::create("tightbeam-darwin-agent", "", &bytes)?)
    } else {
        None
    };
    Ok(VerifiedDarwinCli {
        executable,
        harklight_agent,
        version: identity.version.clone(),
        tag: identity.tag.clone(),
        commit: identity.commit.clone(),
        package_name,
        sha256,
    })
}

fn validate_published_release(
    bytes: &[u8],
    identity: &ReleaseIdentity,
    package_name: &str,
) -> Result<(), String> {
    let value: serde_json::Value = serde_json::from_slice(bytes)
        .map_err(|error| format!("published release provenance is invalid JSON: {error}"))?;
    let object = value
        .as_object()
        .ok_or_else(|| "published release provenance is not an object".to_owned())?;
    if object.get("repository").and_then(serde_json::Value::as_str) != Some(RELEASE_REPOSITORY)
        || object.get("tag").and_then(serde_json::Value::as_str) != Some(identity.tag.as_str())
        || object.get("commit").and_then(serde_json::Value::as_str)
            != Some(identity.commit.as_str())
        || object.get("checksums").and_then(serde_json::Value::as_str) != Some("SHA256SUMS")
        || object
            .get("workflow")
            .and_then(serde_json::Value::as_str)
            .is_none_or(str::is_empty)
    {
        return Err(
            "published release provenance does not match the exact local release".to_owned(),
        );
    }
    if release_version(&identity.tag)? != identity.version {
        return Err("local release version does not match its tag".to_owned());
    }
    let assets = object
        .get("assets")
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| "published release provenance has no asset list".to_owned())?;
    let matching = assets
        .iter()
        .filter(|asset| asset.as_str() == Some(package_name))
        .count();
    if matching != 1 {
        return Err(format!(
            "published release provenance must name {package_name} exactly once"
        ));
    }
    Ok(())
}

fn checksum_for_asset(checksums: &[u8], asset_name: &str) -> Result<String, String> {
    let text = std::str::from_utf8(checksums)
        .map_err(|error| format!("SHA256SUMS is not UTF-8: {error}"))?;
    let mut matching = Vec::new();
    for line in text.lines() {
        let mut fields = line.split_whitespace();
        let Some(digest) = fields.next() else {
            continue;
        };
        let Some(name) = fields.next() else {
            continue;
        };
        if fields.next().is_some() || digest.len() != 64 {
            continue;
        }
        let name = name.strip_prefix('*').unwrap_or(name);
        let name = name.strip_prefix("./").unwrap_or(name);
        if name == asset_name {
            if digest
                .bytes()
                .any(|byte| !byte.is_ascii_digit() && !(b'a'..=b'f').contains(&byte))
            {
                return Err(format!("SHA256SUMS has an invalid digest for {asset_name}"));
            }
            matching.push(digest.to_owned());
        }
    }
    if matching.len() != 1 {
        return Err(format!("SHA256SUMS must name {asset_name} exactly once"));
    }
    Ok(matching.remove(0))
}

fn validate_darwin_package_manifest(
    bytes: &[u8],
    identity: &ReleaseIdentity,
) -> Result<(), String> {
    let value: serde_json::Value = serde_json::from_slice(bytes)
        .map_err(|error| format!("Darwin package manifest is invalid JSON: {error}"))?;
    let is_listed = |field: &str, expected: &str| {
        value
            .get(field)
            .and_then(serde_json::Value::as_array)
            .is_some_and(|values| values.iter().any(|value| value.as_str() == Some(expected)))
    };
    if value.get("name").and_then(serde_json::Value::as_str) != Some("tightbeam")
        || value.get("version").and_then(serde_json::Value::as_str)
            != Some(identity.version.as_str())
        || !is_listed("os", "darwin")
        || !is_listed("cpu", "arm64")
    {
        return Err(
            "selected package is not the matching Darwin arm64 Tightbeam release".to_owned(),
        );
    }
    Ok(())
}

fn validate_archive_listing(archive: &Path) -> Result<(), String> {
    let output = ProcessCommand::new("tar")
        .args(["-tzf", archive.to_str().unwrap_or_default()])
        .output()
        .map_err(|error| format!("cannot inspect Darwin package archive: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "cannot inspect Darwin package archive: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let listing = std::str::from_utf8(&output.stdout)
        .map_err(|error| format!("Darwin package listing is not UTF-8: {error}"))?;
    let mut seen = std::collections::HashSet::new();
    for listed in listing.lines() {
        let path = listed.trim_end_matches('/');
        let parts = path.split('/').collect::<Vec<_>>();
        if path != "tightbeam" && !path.starts_with("tightbeam/")
            || path.starts_with('/')
            || path.contains('\\')
            || parts
                .iter()
                .any(|part| part.is_empty() || *part == "." || *part == "..")
        {
            return Err(format!("Darwin package contains an unsafe path: {listed}"));
        }
        if !seen.insert(path.to_owned()) {
            return Err(format!(
                "Darwin package contains a duplicate path: {listed}"
            ));
        }
    }
    for required in [
        "tightbeam/package.json",
        "tightbeam/release-provenance.json",
        "tightbeam/bin/tightbeam",
    ] {
        if !seen.contains(required) {
            return Err(format!("Darwin package is missing {required}"));
        }
    }
    Ok(())
}

fn archive_member(archive: &Path, member: &str) -> Result<Vec<u8>, String> {
    let output = ProcessCommand::new("tar")
        .args(["-xOzf", archive.to_str().unwrap_or_default(), "--", member])
        .output()
        .map_err(|error| format!("cannot read {member} from Darwin package: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "cannot read {member} from Darwin package: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    if output.stdout.len() > MAX_RELEASE_ASSET_BYTES {
        return Err(format!("Darwin package member is too large: {member}"));
    }
    Ok(output.stdout)
}

trait CeremonyIo {
    fn log(&mut self, message: &str);
    fn warn(&mut self, message: &str);
    fn exec(
        &mut self,
        file: &str,
        args: &[String],
        timeout: Duration,
    ) -> Result<String, ExecFailure>;
    fn dispatch(&mut self, request: &RequestSpec) -> Result<Option<serde_json::Value>, String>;
    fn current_exe(&self) -> Result<PathBuf, String>;
}

struct SystemIo;

impl CeremonyIo for SystemIo {
    fn log(&mut self, message: &str) {
        println!("{message}");
    }

    fn warn(&mut self, message: &str) {
        eprintln!("{message}");
    }

    fn exec(
        &mut self,
        file: &str,
        args: &[String],
        timeout: Duration,
    ) -> Result<String, ExecFailure> {
        let mut command = ProcessCommand::new(file);
        command
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        unsafe {
            command.pre_exec(|| {
                if libc::setpgid(0, 0) == -1 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        reset_sigchld_before_spawn();
        let mut child = command.spawn().map_err(|error| ExecFailure {
            message: error.to_string(),
            stdout: String::new(),
            stderr: String::new(),
            status: None,
            timed_out: false,
        })?;
        let pgid = child.id() as libc::pid_t;
        unsafe {
            // Close the post-spawn race before the child reaches its own `setpgid`.
            // Either side may win; setting the same group twice is harmless.
            libc::setpgid(pgid, pgid);
        }
        let mut stdout = child.stdout.take().expect("stdout was piped");
        let mut stderr = child.stderr.take().expect("stderr was piped");
        let stdout_reader = thread::spawn(move || drain_pipe(&mut stdout));
        let stderr_reader = thread::spawn(move || drain_pipe(&mut stderr));
        let started = Instant::now();
        let status = loop {
            match exited_without_reaping(&child) {
                Ok(true) if stdout_reader.is_finished() && stderr_reader.is_finished() => {
                    break child.wait().expect("observed child must still be waitable");
                }
                Ok(_) if started.elapsed() < timeout => {
                    thread::sleep(Duration::from_millis(10));
                }
                Ok(_) => {
                    if unsafe { libc::killpg(pgid, libc::SIGKILL) } != 0 {
                        report_cleanup(
                            Err::<(), _>(io::Error::last_os_error()),
                            "stop timed-out command",
                            false,
                        );
                    }
                    report_cleanup(child.wait(), "reap timed-out command", false);
                    let stdout = joined_pipe(stdout_reader, "stdout");
                    let stderr = joined_pipe(stderr_reader, "stderr");
                    return Err(ExecFailure {
                        message: format!(
                            "command timed out after {} seconds{}{}",
                            timeout.as_secs(),
                            stdout.partial_note(),
                            stderr.partial_note()
                        ),
                        stdout: stdout.text,
                        stderr: stderr.text,
                        status: None,
                        timed_out: true,
                    });
                }
                Err(error) => {
                    // An error says the child's identity could not be confirmed; ECHILD
                    // says outright that it is no longer ours. That is not permission to
                    // SIGKILL the number it used to have. Signal nothing and wait for
                    // nothing: the child may still be live, so waiting or joining a pipe
                    // it holds could hang this host operation indefinitely.
                    return Err(ExecFailure {
                        message: format!(
                            "wait for {} failed: {error}; process group left unsignalled",
                            display_command(file, args)
                        ),
                        stdout: String::new(),
                        stderr: String::new(),
                        status: None,
                        timed_out: false,
                    });
                }
            }
        };
        let stdout = joined_pipe(stdout_reader, "stdout");
        let stderr = joined_pipe(stderr_reader, "stderr");
        // Success output that could not be read whole is not the child's output,
        // so it is a failure that says so rather than a truncated `Ok`.
        if status.success() && stdout.read_error.is_none() {
            Ok(stdout.text)
        } else {
            Err(ExecFailure {
                message: format!(
                    "process exited with status {status}{}{}",
                    stdout.partial_note(),
                    stderr.partial_note()
                ),
                stdout: stdout.text,
                stderr: stderr.text,
                status: status.code(),
                timed_out: false,
            })
        }
    }

    fn dispatch(&mut self, request: &RequestSpec) -> Result<Option<serde_json::Value>, String> {
        dispatch::send(request)
    }

    fn current_exe(&self) -> Result<PathBuf, String> {
        std::env::current_exe().map_err(|error| error.to_string())
    }
}

pub fn assimilate(args: AssimilateArgs) -> Result<(), String> {
    let mut io = SystemIo;
    assimilate_with(&mut io, args)
}

#[derive(Debug, PartialEq, Eq)]
struct ClientUpdateHost {
    name: String,
    ssh: String,
    cli_bin: Option<String>,
    base_dir: Option<String>,
}

/// One ACP adapter package and the exact version the gateway launches with.
#[derive(Debug, PartialEq, Eq)]
struct AdapterPin {
    package: String,
    version: String,
}

pub fn update_clients(identity: &Identity) -> Result<(), String> {
    let mut io = SystemIo;
    update_clients_with(&mut io, identity)
}

fn update_clients_with(io: &mut dyn CeremonyIo, identity: &Identity) -> Result<(), String> {
    let request = dispatch::build_update_clients_request(identity);
    let response = io.dispatch(&request)?;
    let pins = adapter_pins(response.as_ref())?;
    let hosts = client_update_hosts(response)?;
    let current_version = env!("CARGO_PKG_VERSION");
    let mut failed = 0;

    for host in hosts {
        let cli = update_client_cli(io, &host, current_version);
        if cli.failed {
            failed += 1;
        }
        // Adapters are npm packages, so they update on every platform even when
        // this binary cannot be shipped to the satellite.
        if cli.reachable && !pins.is_empty() {
            if let Some(base_dir) = &host.base_dir {
                if !update_client_adapters(io, &host, base_dir, &pins) && !cli.failed {
                    failed += 1;
                }
            }
        }
    }

    if failed == 0 {
        Ok(())
    } else {
        Err(format!(
            "update-clients failed for {failed} host(s); see per-host outcomes above"
        ))
    }
}

struct ClientCliOutcome {
    failed: bool,
    reachable: bool,
}

fn update_client_cli(
    io: &mut dyn CeremonyIo,
    host: &ClientUpdateHost,
    current_version: &str,
) -> ClientCliOutcome {
    let failure = |reachable| ClientCliOutcome {
        failed: true,
        reachable,
    };
    let Some(cli_bin) = host.cli_bin.as_deref() else {
        io.log(&format!(
            "[update-clients] {}: refused — no CLI path registered",
            host.name
        ));
        return failure(true);
    };
    let remote_cli = format!("{cli_bin}/tightbeam");
    let asked = ssh(
        io,
        false,
        &host.ssh,
        &format!("{} version", remote_path(&remote_cli)),
    );

    match asked {
        Err(error) => {
            let outcome = if error.timed_out {
                "timed out"
            } else if error.status == Some(255) {
                "unreachable"
            } else {
                "question failed"
            };
            io.log(&format!(
                "[update-clients] {}: {outcome} — {}",
                host.name,
                command_failure(&error)
            ));
            failure(!error.timed_out && error.status != Some(255))
        }
        Ok(answer) => match version_answer(&answer) {
            None => {
                io.log(&format!(
                    "[update-clients] {}: question failed — no unambiguous version answer",
                    host.name
                ));
                failure(true)
            }
            Some(version)
                if version == current_version
                    && same_version_is_current(io, host, cli_bin, current_version) =>
            {
                ClientCliOutcome {
                    failed: false,
                    reachable: true,
                }
            }
            Some(version) => {
                let asked_target = ssh(io, false, &host.ssh, "uname -sm");
                let remote_target = match asked_target {
                    Ok(answer) => target_answer(&answer),
                    Err(error) => {
                        io.log(&format!(
                            "[update-clients] {}: target check failed — {}",
                            host.name,
                            command_failure(&error)
                        ));
                        return failure(true);
                    }
                };
                let Some(remote_target) = remote_target else {
                    io.log(&format!(
                        "[update-clients] {}: target check failed — no unambiguous target answer",
                        host.name
                    ));
                    return failure(true);
                };
                if remote_target != local_target_triple() {
                    io.log(&format!(
                        "[update-clients] {}: incompatible — local target {} differs from satellite target {remote_target}",
                        host.name,
                        local_target_triple()
                    ));
                    return failure(true);
                }
                match ship_current_cli(io, false, &host.ssh, cli_bin) {
                    Ok(()) => {
                        let build = match local_release_build(io) {
                            Ok(Some((tag, _, _))) => format!(" as {tag}"),
                            Ok(None) => String::new(),
                            Err(error) => format!(" (release build unreadable: {error})"),
                        };
                        io.log(&format!(
                            "[update-clients] {}: updated ({version} -> {current_version}){build}",
                            host.name
                        ));
                        ClientCliOutcome {
                            failed: false,
                            reachable: true,
                        }
                    }
                    Err(error) => {
                        io.log(&format!(
                            "[update-clients] {}: refused — {}",
                            host.name,
                            command_failure(&error)
                        ));
                        failure(true)
                    }
                }
            }
        },
    }
}

/// For a satellite on this CLI's version: whether its build needs no refresh. Logs
/// the outcome when it does not. A source build compares by version alone.
fn same_version_is_current(
    io: &mut dyn CeremonyIo,
    host: &ClientUpdateHost,
    cli_bin: &str,
    current_version: &str,
) -> bool {
    let current = || {
        format!(
            "[update-clients] {}: already current ({current_version})",
            host.name
        )
    };
    let (tag, build, sha256) = match local_release_build(io) {
        Ok(Some(release)) => release,
        Ok(None) => {
            io.log(&current());
            return true;
        }
        Err(reason) => {
            io.log(&format!(
                "[update-clients] {}: build check failed — {reason}; leaving the CLI as is",
                host.name
            ));
            return true;
        }
    };
    let destination = format!("{cli_bin}/tightbeam");
    match remote_cli_snapshot(io, &host.ssh, &destination)
        .map_err(|error| command_failure(&error))
        .and_then(|snapshot| refresh_decision(&snapshot, current_version, &sha256, Some(build)))
    {
        Ok(RefreshDecision::AlreadyCurrent) => {
            io.log(&format!("{} {tag}", current()));
            true
        }
        Ok(RefreshDecision::Keep(kept)) => {
            io.log(&format!(
                "[update-clients] {}: kept ({current_version}+{kept}, not older than {tag})",
                host.name
            ));
            true
        }
        Ok(RefreshDecision::Update) => false,
        Err(reason) => {
            io.log(&format!(
                "[update-clients] {}: build check failed — {reason}; leaving the CLI as is",
                host.name
            ));
            true
        }
    }
}

/// Bring a satellite's ACP adapters to the gateway's pins, whatever it holds now,
/// and report the versions it holds afterwards. Returns whether every pin holds.
fn update_client_adapters(
    io: &mut dyn CeremonyIo,
    host: &ClientUpdateHost,
    base_dir: &str,
    pins: &[AdapterPin],
) -> bool {
    let adapters_dir = format!("{}/adapters", base_dir.trim_end_matches('/'));
    let before = match installed_adapter_versions(io, host, &adapters_dir, pins) {
        Ok(versions) => versions,
        Err(reason) => {
            io.log(&format!(
                "[update-clients] {}: adapters check failed — {reason}",
                host.name
            ));
            return false;
        }
    };
    if pins_hold(pins, &before) {
        io.log(&format!(
            "[update-clients] {}: adapters current ({})",
            host.name,
            describe_adapters(pins, &before, None)
        ));
        return true;
    }

    // `--save-exact` records the pin itself in the adapters manifest, so a later
    // plain `npm install` in that directory cannot float the packages again.
    let install = format!(
        "npm install --prefix {} --save-exact {}",
        remote_path(&adapters_dir),
        pins.iter()
            .map(|pin| shell_quote(&format!("{}@{}", pin.package, pin.version)))
            .collect::<Vec<_>>()
            .join(" ")
    );
    let installed = ssh(io, false, &host.ssh, &install);
    let after = installed_adapter_versions(io, host, &adapters_dir, pins);
    match (installed, after) {
        (Ok(_), Ok(after)) if pins_hold(pins, &after) => {
            io.log(&format!(
                "[update-clients] {}: adapters updated ({})",
                host.name,
                describe_adapters(pins, &after, Some(&before))
            ));
            true
        }
        (Ok(_), Ok(after)) => {
            io.log(&format!(
                "[update-clients] {}: adapters still differ from this gateway's pins after npm install ({})",
                host.name,
                describe_adapters(pins, &after, Some(&before))
            ));
            false
        }
        (Err(error), after) => {
            let now = after.unwrap_or(before);
            io.log(&format!(
                "[update-clients] {}: adapters update failed — {}; installed now: {}",
                host.name,
                command_failure(&error),
                describe_adapters(pins, &now, None)
            ));
            false
        }
        (Ok(_), Err(reason)) => {
            io.log(&format!(
                "[update-clients] {}: adapters installed but could not be read back — {reason}",
                host.name
            ));
            false
        }
    }
}

/// Read each pinned package's installed version on the satellite (None when absent).
fn installed_adapter_versions(
    io: &mut dyn CeremonyIo,
    host: &ClientUpdateHost,
    adapters_dir: &str,
    pins: &[AdapterPin],
) -> Result<Vec<Option<String>>, String> {
    const READ: &str = "const fs=require('fs'),path=require('path');\
const [dir,...names]=process.argv.slice(1);\
console.log(JSON.stringify(names.map(name=>{try{return JSON.parse(fs.readFileSync(\
path.join(dir,'node_modules',name,'package.json'),'utf8')).version}catch{return null}})))";
    let script = format!(
        "node -e {} {} {}",
        shell_quote(READ),
        remote_path(adapters_dir),
        pins.iter()
            .map(|pin| shell_quote(&pin.package))
            .collect::<Vec<_>>()
            .join(" ")
    );
    let answer = ssh(io, false, &host.ssh, &script).map_err(|error| command_failure(&error))?;
    let last = answer
        .lines()
        .map(str::trim)
        .rfind(|line| !line.is_empty())
        .ok_or_else(|| "no adapter version answer".to_owned())?;
    let versions: Vec<Option<String>> = serde_json::from_str(last)
        .map_err(|error| format!("unreadable adapter version answer {last:?}: {error}"))?;
    if versions.len() == pins.len() {
        Ok(versions)
    } else {
        Err("adapter version answer did not cover every package".to_owned())
    }
}

fn pins_hold(pins: &[AdapterPin], versions: &[Option<String>]) -> bool {
    pins.iter()
        .zip(versions)
        .all(|(pin, version)| version.as_deref() == Some(pin.version.as_str()))
}

fn describe_adapters(
    pins: &[AdapterPin],
    versions: &[Option<String>],
    before: Option<&[Option<String>]>,
) -> String {
    pins.iter()
        .enumerate()
        .map(|(index, pin)| {
            let now = versions[index].as_deref().unwrap_or("missing");
            match before.map(|before| before[index].as_deref().unwrap_or("missing")) {
                Some(was) if was != now => format!("{} {was} -> {now}", pin.package),
                _ => format!("{} {now}", pin.package),
            }
        })
        .collect::<Vec<_>>()
        .join(", ")
}

fn adapter_pins(response: Option<&serde_json::Value>) -> Result<Vec<AdapterPin>, String> {
    let Some(adapters) = response.and_then(|result| result.get("adapters")) else {
        return Ok(Vec::new());
    };
    adapters
        .as_array()
        .ok_or_else(|| "update-clients returned malformed adapter pins".to_owned())?
        .iter()
        .map(|pin| {
            let field = |name: &str| {
                pin.get(name)
                    .and_then(serde_json::Value::as_str)
                    .map(str::to_owned)
                    .ok_or_else(|| format!("update-clients returned an adapter pin without {name}"))
            };
            Ok(AdapterPin {
                package: field("package")?,
                version: field("version")?,
            })
        })
        .collect()
}

fn version_answer(output: &str) -> Option<&str> {
    let answer = output.strip_suffix('\n').unwrap_or(output);
    let answer = answer.strip_suffix('\r').unwrap_or(answer);
    (!answer.is_empty() && !answer.contains(['\r', '\n']) && is_version(answer)).then_some(answer)
}

fn is_version(value: &str) -> bool {
    let (without_build, build) = value
        .split_once('+')
        .map_or((value, None), |(core, suffix)| (core, Some(suffix)));
    if build.is_some_and(|suffix| !valid_version_identifiers(suffix, false)) {
        return false;
    }
    let (core, pre_release) = without_build
        .split_once('-')
        .map_or((without_build, None), |(core, suffix)| (core, Some(suffix)));
    if pre_release.is_some_and(|suffix| !valid_version_identifiers(suffix, true)) {
        return false;
    }
    let mut parts = core.split('.');
    let valid = (0..3).all(|_| {
        parts
            .next()
            .is_some_and(|part| valid_numeric_identifier(part))
    });
    valid && parts.next().is_none()
}

fn valid_numeric_identifier(value: &str) -> bool {
    !value.is_empty()
        && value.bytes().all(|byte| byte.is_ascii_digit())
        && (value == "0" || !value.starts_with('0'))
}

fn valid_version_identifiers(value: &str, reject_numeric_leading_zero: bool) -> bool {
    !value.is_empty()
        && value.split('.').all(|identifier| {
            !identifier.is_empty()
                && identifier
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
                && (!reject_numeric_leading_zero
                    || !identifier.bytes().all(|byte| byte.is_ascii_digit())
                    || valid_numeric_identifier(identifier))
        })
}

fn target_answer(output: &str) -> Option<String> {
    let mut targets = output.lines().filter_map(|line| {
        matches!(line.split_whitespace().next(), Some("Darwin" | "Linux"))
            .then(|| target_from_probe(line))
            .flatten()
    });
    let target = targets.next()?;
    targets
        .all(|candidate| candidate == target)
        .then_some(target)
}

fn client_update_hosts(
    response: Option<serde_json::Value>,
) -> Result<Vec<ClientUpdateHost>, String> {
    let hosts = response
        .as_ref()
        .and_then(|result| result.get("hosts"))
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| "update-clients did not return a host registry".to_owned())?;

    hosts
        .iter()
        .map(|host| {
            Ok(ClientUpdateHost {
                name: host
                    .get("name")
                    .and_then(serde_json::Value::as_str)
                    .ok_or_else(|| "update-clients returned a host without a name".to_owned())?
                    .to_owned(),
                ssh: host
                    .get("ssh")
                    .and_then(serde_json::Value::as_str)
                    .ok_or_else(|| "update-clients returned a satellite without ssh".to_owned())?
                    .to_owned(),
                cli_bin: host
                    .get("cliBin")
                    .and_then(serde_json::Value::as_str)
                    .map(str::to_owned),
                base_dir: host
                    .get("baseDir")
                    .and_then(serde_json::Value::as_str)
                    .map(str::to_owned),
            })
        })
        .collect()
}

fn assimilate_with(io: &mut dyn CeremonyIo, args: AssimilateArgs) -> Result<(), String> {
    let mut fetcher = HttpReleaseAssetFetcher::github();
    assimilate_with_asset_fetcher(io, args, &mut fetcher)
}

fn assimilate_with_asset_fetcher(
    io: &mut dyn CeremonyIo,
    args: AssimilateArgs,
    fetcher: &mut dyn ReleaseAssetFetcher,
) -> Result<(), String> {
    let catalog = &args.catalog;
    validate_harnesses(&args.harnesses, &catalog)?;
    let host_name = args
        .name
        .clone()
        .unwrap_or_else(|| default_assimilate_name(&args.ssh_dest));
    let dry_run = args.dry_run;

    // The probe runs for real even under --dry-run. It writes nothing, and a dry run
    // that cannot observe is worse than no dry run at all: it converted "I checked"
    // into false confidence and passed a host with no node (#73).
    let requirements = preflight::requirements(catalog, &args.harnesses);
    let observation = step(io, "PROBE", probe_failure, |io| {
        let probe = io.exec(
            "ssh",
            &[
                "-o".to_owned(),
                "BatchMode=yes".to_owned(),
                "--".to_owned(),
                args.ssh_dest.clone(),
                preflight::script(&requirements, &remote_path(&args.base_dir)),
            ],
            REMOTE_COMMAND_TIMEOUT,
        )?;
        let observation = preflight::parse(&probe);
        for line in preflight::report(&observation) {
            io.log(&line);
        }
        preflight::verdict(&requirements, &observation, &args.ssh_dest).map_err(|message| {
            ExecFailure {
                message,
                stdout: String::new(),
                stderr: String::new(),
                status: None,
                timed_out: false,
            }
        })?;
        Ok(observation)
    })?;

    let resolved_base = step(io, "DIRS", command_failure, |io| {
        let auth_dirs = args
            .harnesses
            .iter()
            .map(|harness| remote_path(&format!("{}/auth/{harness}", args.base_dir)))
            .collect::<Vec<_>>();
        ssh(
            io,
            dry_run,
            &args.ssh_dest,
            &format!("mkdir -p {}", auth_dirs.join(" ")),
        )?;
        if dry_run {
            // The probe already resolved this read-only. On a host that has never been
            // assimilated there is nothing to resolve, and saying so beats reporting a
            // configured path as though it had been observed.
            return Ok(observation
                .base_dir
                .clone()
                .unwrap_or_else(|| args.base_dir.clone()));
        }
        let resolved = ssh(
            io,
            dry_run,
            &args.ssh_dest,
            &format!("cd {} && pwd", remote_path(&args.base_dir)),
        )?;
        Ok(resolved.trim().to_owned())
    })?;

    step(io, "ADAPTERS", command_failure, |io| {
        ssh(
            io,
            dry_run,
            &args.ssh_dest,
            &format!(
                "cd {} && npm install --prefix adapters {}",
                remote_path(&resolved_base),
                args.harnesses
                    .iter()
                    .map(|name| {
                        catalog
                            .harnesses
                            .iter()
                            .find(|harness| harness.wire_name == *name)
                            .expect("harnesses were validated")
                            .install_package
                            .as_str()
                    })
                    .collect::<Vec<_>>()
                    .join(" ")
            ),
        )
        .map(|_| ())
    })?;

    let cli_bin = format!("{resolved_base}/bin");
    let adapter_bin_dir = format!("{resolved_base}/adapters/node_modules/.bin");
    let remote_target = target_from_probe(&observation.platform);
    let cli_compatible = remote_target.as_deref() == Some(local_target_triple());
    if cli_compatible {
        step(io, "CLI", command_failure, |io| {
            ship_current_cli(io, dry_run, &args.ssh_dest, &cli_bin)
        })?;
    } else if remote_target.as_deref() == Some(DARWIN_AARCH64_TARGET)
        && local_target_triple() == LINUX_X86_64_TARGET
    {
        step(io, "CLI", command_failure, |io| {
            refresh_darwin_cli(io, fetcher, dry_run, &args.ssh_dest, &cli_bin)
        })?;
    } else if remote_target
        .as_deref()
        .is_some_and(|target| target.ends_with("-apple-darwin"))
    {
        let target = remote_target.as_deref().unwrap_or("unknown Darwin target");
        let reason = if target == "x86_64-apple-darwin" {
            "the repository publishes only darwin-aarch64 satellite CLI assets"
        } else {
            "this sender cannot select a published Darwin asset for the observed target"
        };
        let message = format!("unsupported satellite target {target}; {reason}");
        io.log(&format!("[assimilate] CLI... FAILED: {message}"));
        return Err(message);
    } else {
        let target = remote_target.unwrap_or_else(|| "the satellite target".to_owned());
        io.warn(&format!(
            "[assimilate] WARNING: this binary targets {} but the satellite targets {target}; build for {target} and re-run; skipping CLI",
            local_target_triple()
        ));
    }

    if dry_run {
        io.log("[assimilate] REGISTER... skipped (--dry-run)");
    } else {
        let request = dispatch::build_register_host_request(
            &args.identity,
            &host_name,
            &args.ssh_dest,
            &resolved_base,
            &cli_bin,
            &adapter_bin_dir,
        );
        match io.dispatch(&request).map(|_| ()) {
            Ok(()) => io.log("[assimilate] REGISTER... ok"),
            Err(reason) => {
                io.log(&format!("[assimilate] REGISTER... FAILED: {reason}"));
                return Err(reason);
            }
        }
    }

    io.log("Assimilation summary:");
    io.log(&format!("  host: {host_name}"));
    io.log(&format!("  base dir: {resolved_base}"));
    io.log(&format!("  cli bin: {cli_bin}"));
    io.log(&format!("  adapter bin: {adapter_bin_dir}"));
    io.log("  credentials: not transported; onboard independently on this host");
    io.log(&format!(
        "  next: add \"{host_name}\" to an archetype's `where`"
    ));
    Ok(())
}

fn step<T>(
    io: &mut dyn CeremonyIo,
    name: &str,
    failure: fn(&ExecFailure) -> String,
    action: impl FnOnce(&mut dyn CeremonyIo) -> Result<T, ExecFailure>,
) -> Result<T, String> {
    match action(io) {
        Ok(value) => {
            io.log(&format!("[assimilate] {name}... ok"));
            Ok(value)
        }
        Err(error) => {
            let reason = failure(&error);
            io.log(&format!("[assimilate] {name}... FAILED: {reason}"));
            Err(reason)
        }
    }
}

fn run_command(
    io: &mut dyn CeremonyIo,
    dry_run: bool,
    file: &str,
    args: &[String],
) -> Result<String, ExecFailure> {
    if dry_run {
        io.log(&format!("DRY {}", display_command(file, args)));
        Ok(String::new())
    } else {
        io.exec(file, args, REMOTE_COMMAND_TIMEOUT)
    }
}

fn ship_current_cli(
    io: &mut dyn CeremonyIo,
    dry_run: bool,
    ssh_dest: &str,
    cli_bin: &str,
) -> Result<(), ExecFailure> {
    ssh(
        io,
        dry_run,
        ssh_dest,
        &format!("mkdir -p {}", remote_path(cli_bin)),
    )?;
    let executable = io.current_exe().map_err(|message| ExecFailure {
        message,
        stdout: String::new(),
        stderr: String::new(),
        status: None,
        timed_out: false,
    })?;
    if crate::harklight_agent::BUNDLED {
        let agent =
            crate::harklight_agent::local_bundled_agent(&executable).map_err(exec_failure)?;
        ship_harklight_agent(io, dry_run, ssh_dest, cli_bin, &agent)?;
    }
    ship_cli_binary(
        io,
        dry_run,
        ssh_dest,
        cli_bin,
        false,
        &executable,
        env!("CARGO_PKG_VERSION"),
        None,
        None,
    )?;
    if let Some((tag, _build, sha256)) = local_release_build(io).map_err(exec_failure)? {
        write_build_marker(io, dry_run, ssh_dest, cli_bin, &tag, &sha256)?;
    }
    Ok(())
}

/// The satellite CLI runs `tightbeam harklight-agent` from `../libexec`.
fn ship_harklight_agent(
    io: &mut dyn CeremonyIo,
    dry_run: bool,
    ssh_dest: &str,
    cli_bin: &str,
    agent: &Path,
) -> Result<(), ExecFailure> {
    let libexec = format!("{}/libexec", cli_bin.trim_end_matches("/bin"));
    let staged = format!("{libexec}/.harklight-agent.update-{}", std::process::id());
    ssh(
        io,
        dry_run,
        ssh_dest,
        &format!("mkdir -p {}", remote_path(&libexec)),
    )?;
    run_command(
        io,
        dry_run,
        "scp",
        &[
            "-o".to_owned(),
            "BatchMode=yes".to_owned(),
            "--".to_owned(),
            agent.display().to_string(),
            // Literal, not shell-quoted: see the SFTP note in `ship_cli_binary`.
            format!("{ssh_dest}:{staged}"),
        ],
    )?;
    ssh(
        io,
        dry_run,
        ssh_dest,
        &format!(
            "chmod +x {staged} && mv -f {staged} {}",
            remote_path(&format!("{libexec}/harklight-agent")),
            staged = remote_path(&staged)
        ),
    )?;
    Ok(())
}

fn ship_cli_binary(
    io: &mut dyn CeremonyIo,
    dry_run: bool,
    ssh_dest: &str,
    cli_bin: &str,
    ensure_cli_bin: bool,
    executable: &Path,
    expected_version: &str,
    expected_sha256: Option<&str>,
    snapshot: Option<&RemoteCliSnapshot>,
) -> Result<(), ExecFailure> {
    if ensure_cli_bin {
        ssh(
            io,
            dry_run,
            ssh_dest,
            &format!("mkdir -p {}", remote_path(cli_bin)),
        )?;
    }
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let staged_cli = format!("{cli_bin}/.tightbeam.update-{}-{nonce}", std::process::id());
    let shipped = (|| {
        run_command(
            io,
            dry_run,
            "scp",
            &[
                "-o".to_owned(),
                "BatchMode=yes".to_owned(),
                "--".to_owned(),
                executable.display().to_string(),
                // NOT `shell_quote`d, unlike every `ssh` command below. scp has shipped the
                // SFTP protocol by default since OpenSSH 9.0, and SFTP takes this path
                // LITERALLY -- there is no remote shell to remove quotes, so quoting it
                // makes the quotes part of the filename and the parent directory does not
                // exist. Measured on OpenSSH_9.6p1:
                //   dest open "'/home/example/.tightbeam/bin/.tightbeam.update-...'": No such
                //   file or directory
                // while the same unquoted destination lands. Spaces survive regardless,
                // because SFTP never word-splits; the quoting only ever existed to survive
                // a shell that is no longer in the path. `remote_path` above stays quoted --
                // those DO reach a shell.
                format!("{ssh_dest}:{staged_cli}"),
            ],
        )?;
        ssh(
            io,
            dry_run,
            ssh_dest,
            &format!("chmod +x {}", remote_path(&staged_cli)),
        )?;
        if let Some(expected) = expected_sha256 {
            let answer = ssh(
                io,
                dry_run,
                ssh_dest,
                &format!("shasum -a 256 {}", remote_path(&staged_cli)),
            )?;
            if !dry_run && sha256_from_shasum(&answer) != Some(expected) {
                let message = format!(
                    "staged CLI failed SHA-256 verification: expected {expected}, got {:?}",
                    answer.trim()
                );
                return Err(ExecFailure {
                    message: message.clone(),
                    stdout: answer,
                    stderr: message,
                    status: None,
                    timed_out: false,
                });
            }
        }
        let answer = ssh(
            io,
            dry_run,
            ssh_dest,
            &format!("{} version", remote_path(&staged_cli)),
        )?;
        if !dry_run && version_answer(&answer) != Some(expected_version) {
            let message = format!(
                "staged CLI failed verification: expected exact version {}, got {:?}",
                expected_version, answer
            );
            return Err(ExecFailure {
                message: message.clone(),
                stdout: answer,
                stderr: message,
                status: None,
                timed_out: false,
            });
        }
        let destination = format!("{cli_bin}/tightbeam");
        if let Some(snapshot) = snapshot {
            ssh(
                io,
                dry_run,
                ssh_dest,
                &promotion_script(cli_bin, &destination, &staged_cli, snapshot),
            )?;
        } else {
            ssh(
                io,
                dry_run,
                ssh_dest,
                &format!(
                    "mv -f {} {}",
                    remote_path(&staged_cli),
                    remote_path(&destination)
                ),
            )?;
        }
        Ok(())
    })();

    if let Err(mut error) = shipped {
        if let Err(cleanup) = ssh(
            io,
            dry_run,
            ssh_dest,
            &format!("rm -f {}", remote_path(&staged_cli)),
        ) {
            let message = format!(
                "{}; staged cleanup failed: {}",
                command_failure(&error),
                command_failure(&cleanup)
            );
            error.message = message.clone();
            error.stdout.clear();
            error.stderr = message;
        }
        return Err(error);
    }

    Ok(())
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum RemoteCliSnapshot {
    Missing,
    /// `build` is the release build number from the satellite's build marker, and is
    /// known only when the marker names the binary actually installed.
    Present {
        version: String,
        sha256: String,
        build: Option<u64>,
    },
}

/// Beside each shipped CLI: `<tag> <sha256>` of the release build it came from.
/// A satellite CLI answers only its version, so this is how the next refresh tells
/// two builds of one version apart.
const BUILD_MARKER: &str = ".tightbeam-build";

fn build_marker_path(cli_bin: &str) -> String {
    format!("{}/{BUILD_MARKER}", cli_bin.trim_end_matches('/'))
}

/// The release build number in a tag such as `v0.1.17+7393`.
fn tag_build(tag: &str) -> Result<Option<u64>, String> {
    match tag.split_once('+') {
        None => Ok(None),
        Some((_, build)) => build
            .parse()
            .map(Some)
            .map_err(|error| format!("release tag {tag} has an unreadable build number: {error}")),
    }
}

/// The build marker's build number, when the marker names the binary with `sha256`.
fn marker_build(line: Option<&str>, sha256: &str) -> Result<Option<u64>, String> {
    let Some(line) = line else {
        return Ok(None);
    };
    let fields: Vec<&str> = line.split_whitespace().collect();
    match fields.as_slice() {
        [tag, marked] if *marked == sha256 => tag_build(tag),
        _ => Ok(None),
    }
}

fn write_build_marker(
    io: &mut dyn CeremonyIo,
    dry_run: bool,
    ssh_dest: &str,
    cli_bin: &str,
    tag: &str,
    sha256: &str,
) -> Result<(), ExecFailure> {
    let marker = build_marker_path(cli_bin);
    let staged = format!("{marker}.update-{}", std::process::id());
    ssh(
        io,
        dry_run,
        ssh_dest,
        &format!(
            "printf '%s %s\\n' {} {} > {staged} && mv -f {staged} {}",
            shell_quote(tag),
            shell_quote(sha256),
            remote_path(&marker),
            staged = remote_path(&staged)
        ),
    )
    .map(|_| ())
}

/// This CLI's release tag, build number and binary SHA-256, when it runs from a
/// packaged release. A source build has none and compares by version alone.
fn local_release_build(io: &dyn CeremonyIo) -> Result<Option<(String, u64, String)>, String> {
    let executable = io.current_exe()?;
    let packaged = executable
        .parent()
        .and_then(Path::parent)
        .is_some_and(|root| root.join("release-provenance.json").exists());
    if !packaged {
        return Ok(None);
    }
    let identity = current_release_identity(io)?;
    let Some(build) = tag_build(&identity.tag)? else {
        return Ok(None);
    };
    let bytes = fs::read(&executable)
        .map_err(|error| format!("cannot read this CLI to hash it: {error}"))?;
    Ok(Some((identity.tag, build, sha256_hex(&bytes))))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RefreshDecision {
    Update,
    AlreadyCurrent,
    /// The satellite holds this newer or equal build of the same version.
    Keep(u64),
}

fn refresh_darwin_cli(
    io: &mut dyn CeremonyIo,
    fetcher: &mut dyn ReleaseAssetFetcher,
    dry_run: bool,
    ssh_dest: &str,
    cli_bin: &str,
) -> Result<(), ExecFailure> {
    let identity = current_release_identity(io).map_err(exec_failure)?;
    let artifact = fetch_verified_darwin_cli(fetcher, &identity).map_err(exec_failure)?;
    io.log(&format!(
        "[assimilate] CLI selected {} for {} ({}, {})",
        artifact.package_name, DARWIN_AARCH64_TARGET, artifact.tag, artifact.commit
    ));

    if dry_run {
        if let Some(agent) = &artifact.harklight_agent {
            ship_harklight_agent(io, true, ssh_dest, cli_bin, &agent.path)?;
        }
        return ship_cli_binary(
            io,
            true,
            ssh_dest,
            cli_bin,
            true,
            &artifact.executable.path,
            &artifact.version,
            Some(&artifact.sha256),
            None,
        );
    }

    let destination = format!("{cli_bin}/tightbeam");
    let snapshot = remote_cli_snapshot(io, ssh_dest, &destination)?;
    let decision = refresh_decision(
        &snapshot,
        &artifact.version,
        &artifact.sha256,
        tag_build(&artifact.tag).map_err(exec_failure)?,
    )
    .map_err(exec_failure)?;
    // The bundled Agent travels with the CLI build; a kept newer build keeps its own.
    if !matches!(decision, RefreshDecision::Keep(_)) {
        if let Some(agent) = &artifact.harklight_agent {
            ship_harklight_agent(io, false, ssh_dest, cli_bin, &agent.path)?;
        }
    }
    match decision {
        RefreshDecision::AlreadyCurrent => {
            io.log(&format!(
                "[assimilate] CLI already current ({}, {})",
                artifact.version, artifact.tag
            ));
            return Ok(());
        }
        RefreshDecision::Keep(build) => {
            io.log(&format!(
                "[assimilate] CLI kept: the satellite holds {}+{build}, not older than {}",
                artifact.version, artifact.tag
            ));
            return Ok(());
        }
        RefreshDecision::Update => {}
    }

    let prior_version = match &snapshot {
        RemoteCliSnapshot::Missing => "missing".to_owned(),
        RemoteCliSnapshot::Present {
            version,
            build: Some(build),
            ..
        } => format!("{version}+{build}"),
        RemoteCliSnapshot::Present { version, .. } => version.clone(),
    };
    ship_cli_binary(
        io,
        false,
        ssh_dest,
        cli_bin,
        true,
        &artifact.executable.path,
        &artifact.version,
        Some(&artifact.sha256),
        Some(&snapshot),
    )?;
    write_build_marker(
        io,
        false,
        ssh_dest,
        cli_bin,
        &artifact.tag,
        &artifact.sha256,
    )?;
    io.log(&format!(
        "[assimilate] CLI updated ({prior_version} -> {} from {})",
        artifact.version, artifact.package_name
    ));
    Ok(())
}

fn remote_cli_snapshot(
    io: &mut dyn CeremonyIo,
    ssh_dest: &str,
    destination: &str,
) -> Result<RemoteCliSnapshot, ExecFailure> {
    let path = remote_path(destination);
    let marker = remote_path(&format!(
        "{}/{BUILD_MARKER}",
        destination
            .rsplit_once('/')
            .map_or(".", |(directory, _)| directory)
    ));
    let script = format!(
        "if [ -L {path} ]; then printf 'symlink\\n'; elif [ ! -e {path} ]; then printf 'missing\\n'; elif [ ! -f {path} ] || [ ! -x {path} ]; then printf 'invalid\\n'; else printf 'present\\n'; {path} version; {{ shasum -a 256 {path} 2>/dev/null || sha256sum {path}; }}; if [ -f {marker} ]; then head -n 1 {marker}; fi; fi"
    );
    let output = ssh(io, false, ssh_dest, &script)?;
    let mut lines = output.lines();
    match lines.next().unwrap_or_default() {
        "missing" => Ok(RemoteCliSnapshot::Missing),
        "symlink" => Err(exec_failure(
            "existing satellite CLI is a symlink; refusing to replace it",
        )),
        "invalid" => Err(exec_failure(
            "existing satellite CLI is not a regular executable; refusing to replace it",
        )),
        "present" => {
            let version = lines
                .next()
                .filter(|line| is_version(line))
                .ok_or_else(|| exec_failure("existing satellite CLI returned an invalid version"))?
                .to_owned();
            let sha256 = lines
                .next()
                .and_then(sha256_from_shasum)
                .ok_or_else(|| exec_failure("cannot read existing satellite CLI SHA-256"))?
                .to_owned();
            let build = marker_build(lines.next(), &sha256).map_err(exec_failure)?;
            Ok(RemoteCliSnapshot::Present {
                version,
                sha256,
                build,
            })
        }
        other => Err(exec_failure(format!(
            "cannot classify existing satellite CLI state: {other:?}"
        ))),
    }
}

fn sha256_from_shasum(output: &str) -> Option<&str> {
    let digest = output.split_whitespace().next()?;
    (digest.len() == 64
        && digest
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)))
    .then_some(digest)
}

fn stable_version_components(version: &str) -> Option<[u64; 3]> {
    let (version, _build) = version
        .split_once('+')
        .map_or((version, None), |(version, build)| (version, Some(build)));
    if version.contains('-') {
        return None;
    }
    let mut parts = version.split('.');
    let first = parts.next()?.parse().ok()?;
    let second = parts.next()?.parse().ok()?;
    let third = parts.next()?.parse().ok()?;
    parts.next().is_none().then_some([first, second, third])
}

fn refresh_decision(
    snapshot: &RemoteCliSnapshot,
    target_version: &str,
    target_sha256: &str,
    target_build: Option<u64>,
) -> Result<RefreshDecision, String> {
    let RemoteCliSnapshot::Present {
        version,
        sha256,
        build,
    } = snapshot
    else {
        return Ok(RefreshDecision::Update);
    };
    let current = stable_version_components(version).ok_or_else(|| {
        format!("existing satellite CLI version is not a stable release: {version}")
    })?;
    let target = stable_version_components(target_version)
        .ok_or_else(|| format!("selected release version is not stable: {target_version}"))?;
    match current.cmp(&target) {
        std::cmp::Ordering::Greater => Err(format!(
            "existing satellite CLI {version} is newer than selected release {target_version}; preserving it"
        )),
        std::cmp::Ordering::Less => Ok(RefreshDecision::Update),
        std::cmp::Ordering::Equal if sha256 == target_sha256 => Ok(RefreshDecision::AlreadyCurrent),
        // Same version, another binary: the release build decides. A satellite CLI
        // without a marker predates build markers, so it is older than any build
        // that carries one.
        std::cmp::Ordering::Equal => match (build, target_build) {
            (Some(current), Some(target)) if *current >= target => {
                Ok(RefreshDecision::Keep(*current))
            }
            (_, Some(_)) => Ok(RefreshDecision::Update),
            (_, None) => Err(format!(
                "existing satellite CLI has version {version} but a different build digest; refusing to replace it by inference"
            )),
        },
    }
}

fn promotion_script(
    cli_bin: &str,
    destination: &str,
    staged: &str,
    snapshot: &RemoteCliSnapshot,
) -> String {
    let lock = remote_path(&format!("{cli_bin}/.tightbeam-refresh.lock"));
    let destination = remote_path(destination);
    let staged = remote_path(staged);
    let state_check = match snapshot {
        RemoteCliSnapshot::Missing => format!(
            "if [ -L {destination} ] || [ -e {destination} ]; then echo 'satellite CLI appeared during refresh' >&2; exit 73; fi"
        ),
        RemoteCliSnapshot::Present { sha256, .. } => format!(
            "if [ -L {destination} ] || [ ! -f {destination} ] || [ ! -x {destination} ]; then echo 'satellite CLI changed during refresh' >&2; exit 73; fi; actual=$(shasum -a 256 {destination} | awk '{{print $1}}'); if [ \"$actual\" != {} ]; then echo 'satellite CLI changed during refresh' >&2; exit 73; fi",
            shell_quote(sha256)
        ),
    };
    // The destination is Darwin. Keep a persistent lock inode and acquire its
    // kernel lock through a descriptor opened by this shell. The descriptor is
    // inherited by child commands, so an interrupted shell cannot release the
    // lock while a surviving promotion child can still mutate the destination.
    let locked_promotion = format!("{state_check}; mv -f {staged} {destination}");
    format!(
        "set -eu; lock={lock}; if [ -L \"$lock\" ] || {{ [ -e \"$lock\" ] && [ ! -f \"$lock\" ]; }}; then echo 'satellite CLI refresh lock is not a regular file' >&2; exit 73; fi; exec 9>>\"$lock\"; /usr/bin/lockf -s -t 0 9; {locked_promotion}"
    )
}

fn exec_failure(message: impl Into<String>) -> ExecFailure {
    let message = message.into();
    ExecFailure {
        message: message.clone(),
        stdout: String::new(),
        stderr: message,
        status: None,
        timed_out: false,
    }
}

fn ssh(
    io: &mut dyn CeremonyIo,
    dry_run: bool,
    ssh_dest: &str,
    script: &str,
) -> Result<String, ExecFailure> {
    run_command(
        io,
        dry_run,
        "ssh",
        &[
            "-o".to_owned(),
            "BatchMode=yes".to_owned(),
            "--".to_owned(),
            ssh_dest.to_owned(),
            script.to_owned(),
        ],
    )
}

fn command_failure(error: &ExecFailure) -> String {
    let stderr = error.stderr.trim();
    if !stderr.is_empty() {
        return stderr.to_owned();
    }
    let stdout = error.stdout.trim();
    if !stdout.is_empty() {
        return stdout.to_owned();
    }
    error.message.clone()
}

/// Reachability is the only thing left to classify here: the probe script exits 0 and
/// labels its findings, so a missing binary arrives as a verdict from `preflight`
/// rather than as an exit status this has to guess at by counting stdout lines.
fn probe_failure(error: &ExecFailure) -> String {
    let reason = command_failure(error);
    let lower = reason.to_ascii_lowercase();
    if lower.contains("permission denied")
        || lower.contains("publickey")
        || lower.contains("authentication")
    {
        return "ssh authentication failed; set up ssh keys for non-interactive access".to_owned();
    }
    reason
}

pub fn default_assimilate_name(ssh_dest: &str) -> String {
    ssh_dest.rsplit('@').next().unwrap_or(ssh_dest).to_owned()
}

fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\"'\"'"))
}

fn remote_path(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("~/") {
        if !rest.is_empty()
            && rest
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b"._/-".contains(&byte))
        {
            return path.to_owned();
        }
        return format!("~/{}", shell_quote(rest));
    }
    shell_quote(path)
}

fn display_command(file: &str, args: &[String]) -> String {
    std::iter::once(file)
        .chain(args.iter().map(String::as_str))
        .map(shell_quote)
        .collect::<Vec<_>>()
        .join(" ")
}

fn local_target_triple() -> &'static str {
    env!("TIGHTBEAM_BUILD_TARGET")
}

fn target_from_probe(output: &str) -> Option<String> {
    let first = output.lines().next()?;
    let mut parts = first.split_whitespace();
    let os = parts.next()?;
    let arch = parts.next()?;
    match (os, arch) {
        ("Darwin", "arm64" | "aarch64") => Some("aarch64-apple-darwin".to_owned()),
        ("Darwin", "x86_64") => Some("x86_64-apple-darwin".to_owned()),
        ("Linux", "aarch64" | "arm64") => Some("aarch64-unknown-linux-gnu".to_owned()),
        ("Linux", "x86_64" | "amd64") => Some("x86_64-unknown-linux-gnu".to_owned()),
        _ => Some(format!(
            "{}-unknown-{}",
            arch.to_ascii_lowercase(),
            os.to_ascii_lowercase()
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn temporary_release_cleanup_preserves_the_os_diagnostic() {
        const INNER: &str = "TIGHTBEAM_CLEANUP_DIAGNOSTIC_INNER";
        if std::env::var_os(INNER).is_some() {
            let staged = TemporaryFile::create("private-cleanup-path", "", b"fixture").unwrap();
            let path = staged.path.clone();
            fs::remove_file(&path).unwrap();
            fs::create_dir(&path).unwrap();
            drop(staged);
            assert!(path.is_dir());
            fs::remove_dir_all(path).unwrap();
            return;
        }

        // Removing a directory as a file has an OS-specific kind and message.
        let probe = TemporaryFile::create("cleanup-diagnostic-probe", "", b"fixture").unwrap();
        fs::remove_file(&probe.path).unwrap();
        fs::create_dir(&probe.path).unwrap();
        let expected_error = fs::remove_file(&probe.path).unwrap_err();
        fs::remove_dir(&probe.path).unwrap();

        let result = ProcessCommand::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "ceremonies::tests::temporary_release_cleanup_preserves_the_os_diagnostic",
                "--nocapture",
            ])
            .env(INNER, "1")
            .output()
            .unwrap();
        assert!(result.status.success(), "{result:?}");
        let stderr = String::from_utf8(result.stderr).unwrap();
        assert!(
            stderr.contains(&format!(
                "Could not remove temporary release file ({:?}: {expected_error})",
                expected_error.kind()
            )),
            "{stderr}"
        );
        assert!(!stderr.contains("private-cleanup-path"));
    }

    // Synthetic sentinel only; it never names a real credential.
    const SENTINEL_KEY: &str = "sk-fixture-SENTINEL-0123456789abcdef";

    fn serve_once(status_line: &'static str, body: String) -> String {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0u8; 4096];
            let _ = stream.read(&mut request);
            let response = format!(
                "HTTP/1.1 {status_line}\r\ncontent-type: application/json\r\n\
                 content-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(response.as_bytes()).unwrap();
        });
        format!("http://{addr}")
    }

    #[test]
    fn local_openai_rejection_keeps_the_body_and_masks_an_echoed_key() {
        let echoed = format!(
            r#"{{"error":{{"message":"Incorrect API key provided: {}****. See docs.","code":"invalid_api_key"}}}}"#,
            &SENTINEL_KEY[..14]
        );
        let endpoint = serve_once("401 Unauthorized", echoed);
        let error = validate_local_openai_endpoint_with_timeout(
            &endpoint,
            Some(SENTINEL_KEY),
            "fixture-host",
            Duration::from_secs(5),
        )
        .unwrap_err();
        assert!(error.contains("HTTP 401"), "{error}");
        assert!(error.contains("\"code\":\"invalid_api_key\""), "{error}");
        assert!(
            error.contains("Incorrect API key provided: [REDACTED:presented_secret]****"),
            "{error}"
        );
        assert!(!error.contains(&SENTINEL_KEY[..8]), "{error}");
        assert!(error.contains("Nothing was banked"), "{error}");
    }

    #[test]
    fn presented_secret_redaction_masks_whole_and_prefix_echoes_only() {
        let text = format!(
            "full {SENTINEL_KEY} prefix {} short sk-fix end",
            &SENTINEL_KEY[..10]
        );
        assert_eq!(
            presented_secret_redacted(&text, SENTINEL_KEY),
            "full [REDACTED:presented_secret] prefix [REDACTED:presented_secret] short sk-fix end"
        );
        assert_eq!(
            presented_secret_redacted("naïve body", "abcdefghij"),
            "naïve body"
        );
        assert_eq!(presented_secret_redacted("no secret", ""), "no secret");
    }

    #[test]
    fn an_unreadable_rejection_body_names_the_read_error() {
        let read = Err(io::Error::new(io::ErrorKind::UnexpectedEof, "fixture eof"));
        assert_eq!(
            rejected_body_text(read, SENTINEL_KEY),
            "<unreadable response body: fixture eof>"
        );
    }

    struct FailsAfter(&'static [u8]);

    impl Read for FailsAfter {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            if self.0.is_empty() {
                return Err(io::Error::new(io::ErrorKind::Other, "fixture pipe fault"));
            }
            let count = self.0.len().min(buffer.len());
            buffer[..count].copy_from_slice(&self.0[..count]);
            self.0 = &self.0[count..];
            Ok(count)
        }
    }

    #[test]
    fn a_failed_pipe_read_is_reported_partial_with_its_bytes() {
        let reader = thread::spawn(|| drain_pipe(&mut FailsAfter(b"partial")));
        let output = joined_pipe(reader, "stdout");
        assert_eq!(output.text, "partial");
        assert_eq!(
            output.partial_note(),
            "; stdout is partial: reading it failed after 7 bytes: fixture pipe fault"
        );

        let whole = joined_pipe(thread::spawn(|| drain_pipe(&mut &b"whole"[..])), "stderr");
        assert_eq!(
            (whole.text.as_str(), whole.partial_note()),
            ("whole", String::new())
        );
    }

    #[test]
    fn cursor_prerequisite_refuses_before_the_gateway_begins_or_reads_a_key() {
        let endpoint = Endpoint {
            base: "http://unused.invalid".to_owned(),
            token: "unused".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let error = onboard_with_cursor_prerequisite_and_provisioning(
            &Identity::User("operator".to_owned()),
            "cursor",
            true,
            false,
            None,
            None,
            &endpoint,
            |_, _, _| panic!("gateway begin must not run before the prerequisite"),
            |_, _| panic!("harness lookup must not run before the prerequisite"),
            |_| Err("dedicated Cursor identity is absent".to_owned()),
            dispatch::Provisioned::GatewayHost,
        )
        .unwrap_err();

        assert_eq!(error, "dedicated Cursor identity is absent");
    }

    /// Serializes the tests that drive `emit_delivery`, because `write_delivery_file` writes into
    /// the process-wide current directory (the shared crate root under `cargo test`) and each such
    /// test globs + deletes `onboard-delivery-openai-*.json` to clean up. Without this lock two of
    /// them running in parallel delete each other's file mid-run. Poison is ignored: a panicking
    /// assertion in one test must surface as that test's failure, not as a poison error masking it
    /// in the next.
    static DELIVERY_CWD_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn antigravity_native_login_uses_only_the_owning_hosts_verified_plan() {
        let endpoint = Endpoint {
            base: "http://fixture.invalid".into(),
            token: "fixture-token".into(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let identity = Identity::User("fixture-user".into());
        let plan = serde_json::json!({
            "status": "native_login", "machine": "fixture-target",
            "binary": "/fixture/antigravity/agy", "home": "/fixture/antigravity/home"
        });
        for code in [0, 130] {
            let result = onboard_antigravity(
                &identity,
                &endpoint,
                Some("fixture-target"),
                true,
                |_, request, _| {
                    let body: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
                    assert_eq!(body["params"]["phase"], "begin");
                    assert_eq!(body["params"]["machine"], "fixture-target");
                    assert!(body["params"].get("leaseId").is_none());
                    Ok(Some(plan.clone()))
                },
                |command| {
                    assert_eq!(command.get_program(), "/usr/bin/python3");
                    let args: Vec<_> = command.get_args().collect();
                    assert_eq!(args[3], "login");
                    let request: serde_json::Value =
                        serde_json::from_str(args[4].to_str().unwrap()).unwrap();
                    assert_eq!(request["home"], plan["home"]);
                    assert_eq!(request["binary"], plan["binary"]);
                    assert!(request["pins"].as_object().unwrap().len() >= 3);
                    ProcessCommand::new("/bin/sh")
                        .args(["-c", &format!("exit {code}")])
                        .status()
                },
            );
            assert_eq!(result.is_ok(), code == 0);
        }
        let refusal = onboard_antigravity(
            &identity,
            &endpoint,
            Some("wrong-target"),
            true,
            |_, _, _| Ok(Some(plan)),
            |_| panic!("wrong host must not launch"),
        );
        assert!(refusal.unwrap_err().contains("execution host"));
        let refusal = onboard_antigravity(
            &identity,
            &endpoint,
            None,
            false,
            |_, _, _| panic!("no terminal must not provision"),
            |_| panic!("no terminal must not launch"),
        );
        assert!(refusal.unwrap_err().contains("in a terminal"));
        let refusal = onboard_antigravity(
            &identity,
            &endpoint,
            None,
            true,
            |_, _, _| Err("Antigravity is disabled".into()),
            |_| panic!("server refusal must not launch"),
        );
        assert_eq!(refusal.unwrap_err(), "Antigravity is disabled");

        let spawn_err = onboard_antigravity(
            &identity,
            &endpoint,
            Some("fixture-target"),
            true,
            |_, _, _| {
                Ok(Some(serde_json::json!({
                    "status": "native_login", "machine": "fixture-target",
                    "binary": "/fixture/antigravity/agy", "home": "/fixture/antigravity/home"
                })))
            },
            |_| {
                Err(std::io::Error::new(
                    std::io::ErrorKind::NotFound,
                    "python3 missing",
                ))
            },
        );
        let spawn_err = spawn_err.unwrap_err();
        assert!(spawn_err.contains("python3 missing"), "got: {spawn_err}");

        let exit_err = onboard_antigravity(
            &identity,
            &endpoint,
            Some("fixture-target"),
            true,
            |_, _, _| {
                Ok(Some(serde_json::json!({
                    "status": "native_login", "machine": "fixture-target",
                    "binary": "/fixture/antigravity/agy", "home": "/fixture/antigravity/home"
                })))
            },
            |_| {
                ProcessCommand::new("/bin/sh")
                    .args(["-c", "exit 42"])
                    .status()
            },
        );
        let exit_err = exit_err.unwrap_err();
        assert!(exit_err.contains("exit 42"), "got: {exit_err}");
    }

    #[test]
    fn embedded_antigravity_target_runtime_tolerates_omitted_defaults_and_reports_concrete_errors()
    {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "tb-agy-runtime-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let home = dir.join("home");
        let config = home.join(".gemini").join("antigravity-cli");
        let settings = config.join("settings.json");
        let binary = dir.join("agy");
        std::fs::create_dir_all(&config).unwrap();
        for p in [&dir, &home, &home.join(".gemini"), &config] {
            std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let content = b"#!/bin/sh\nexit 0\n";
        std::fs::write(&binary, content).unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();

        let digest_out = ProcessCommand::new("/usr/bin/python3")
            .args([
                "-I",
                "-c",
                "import hashlib, platform, sys; cpu={'aarch64':'arm64','arm64':'arm64','amd64':'x86_64'}.get(platform.machine().lower(), platform.machine().lower()); print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest()); print(f'{platform.system().lower()}_{cpu}')",
                binary.to_str().unwrap(),
            ])
            .output()
            .unwrap();
        assert!(digest_out.status.success());
        let stdout = String::from_utf8(digest_out.stdout).unwrap();
        let mut lines = stdout.lines();
        let digest = lines.next().unwrap();
        let host_platform = lines.next().unwrap();

        let request = serde_json::json!({
            "binary": binary.to_str().unwrap(),
            "home": home.to_str().unwrap(),
            "pins": {
                digest: {"platform": host_platform, "version": "1.5.22", "args": ["acp"]}
            },
            "settings": {
                "agentMode": "",
                "allowNonWorkspaceAccess": false,
                "enableTerminalSandbox": false,
                "toolPermission": "strict"
            }
        });

        let run_probe = || {
            ProcessCommand::new("/usr/bin/python3")
                .args([
                    "-I",
                    "-c",
                    include_str!("../../priv/antigravity/target_runtime.py"),
                    "probe",
                    &request.to_string(),
                ])
                .output()
                .unwrap()
        };

        // Omitted default-false booleans + normal extra runtime fields pass
        std::fs::write(
            &settings,
            r#"{"agentMode":"","toolPermission":"strict","selectedModel":"gemini-test"}"#,
        )
        .unwrap();
        let ok = run_probe();
        assert!(
            ok.status.success(),
            "stderr: {}",
            String::from_utf8_lossy(&ok.stderr)
        );

        // Security violation reports exact key in JSON error
        std::fs::write(
            &settings,
            r#"{"toolPermission":"strict","allowNonWorkspaceAccess":true}"#,
        )
        .unwrap();
        let bad = run_probe();
        assert!(!bad.status.success());
        let payload: serde_json::Value = serde_json::from_slice(&bad.stdout).unwrap();
        assert!(
            payload["error"]
                .as_str()
                .unwrap()
                .contains("allowNonWorkspaceAccess"),
            "payload: {payload}"
        );

        // Non-private directory reports mode in JSON error
        std::fs::remove_file(&settings).unwrap();
        std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o755)).unwrap();
        let perm = run_probe();
        assert!(!perm.status.success());
        let payload: serde_json::Value = serde_json::from_slice(&perm.stdout).unwrap();
        assert!(
            payload["error"].as_str().unwrap().contains("0755"),
            "payload: {payload}"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn daemon_credential_onboarding_never_requests_or_receives_staging_path() {
        let endpoint = Endpoint {
            base: "http://daemon-credential-fixture.invalid".to_owned(),
            token: "fixture-token".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let sent = std::sync::Mutex::new(Vec::new());

        onboard_for_machine(
            &Identity::User("fixture-user".to_owned()),
            "opencode-go",
            false,
            true,
            None,
            None,
            &endpoint,
            Some("fixture-machine"),
            |_, request, _| {
                let body: serde_json::Value = serde_json::from_str(&request.body_json).unwrap();
                sent.lock().unwrap().push(body.clone());
                match body
                    .pointer("/params/phase")
                    .and_then(serde_json::Value::as_str)
                {
                    Some("begin") => Ok(Some(serde_json::json!({
                        "status": "ready",
                        "leaseId": "fixture-lease",
                        "leaseTtlMs": 300_000
                    }))),
                    Some("finish") => Ok(Some(serde_json::json!({
                        "status": "onboarded",
                        "credentialKind": "apiKey"
                    }))),
                    phase => panic!("unexpected daemon onboarding phase: {phase:?}"),
                }
            },
            |_, _| Ok(None),
        )
        .expect("daemon credential ceremony completes without local staging");

        let sent = sent.into_inner().unwrap();
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[0]["params"]["source"], "daemonCredential");
        assert!(
            sent.iter()
                .all(|body| body.pointer("/params/stagingPath").is_none())
        );
        assert!(
            sent.iter()
                .all(|body| !body.to_string().contains("fake-daemon-key"))
        );
    }

    /// The refusal is the whole value of not reading a key from a terminal, so
    /// the sentence is pinned rather than the `isatty` branch that produces it
    /// (which a unit test cannot stub). It must name the pipe form, because that
    /// is the remedy the operator needs -- a bare "refused" would leave them
    /// guessing at an invocation that does not exist anywhere else.
    #[test]
    fn refusing_a_terminal_names_the_pipe_form() {
        let anthropic = api_key_needs_a_pipe("anthropic");
        assert!(anthropic.contains("printenv ANTHROPIC_API_KEY"));
        assert!(anthropic.contains("tightbeam onboard anthropic --api-key"));
        assert!(anthropic.contains("scrollback"));

        let cursor = api_key_needs_a_pipe("cursor");
        assert!(cursor.contains("printenv CURSOR_API_KEY"));
        assert!(cursor.contains("tightbeam onboard cursor --api-key"));
        assert!(!cursor.contains("anthropic"));

        let openai = api_key_needs_a_pipe("openai");
        assert!(openai.contains("printenv OPENAI_API_KEY"));
        assert!(openai.contains("tightbeam onboard openai --api-key"));
        assert!(!openai.contains("anthropic"));
    }

    #[test]
    fn opencode_go_terminal_remedy_names_only_the_environment_variable() {
        let message = api_key_needs_a_pipe("opencode-go");

        assert!(message.contains("printenv OPENCODE_API_KEY"));
        assert!(message.contains("onboard opencode-go --api-key"));
    }

    #[test]
    fn local_openai_terminal_remedy_names_endpoint_and_local_key_variable() {
        let message = api_key_needs_a_pipe("local-openai");

        assert!(message.contains("printenv LOCAL_OPENAI_API_KEY"));
        assert!(message.contains("onboard local-openai --name NAME --endpoint URL --api-key"));
        assert!(!message.contains("ANTHROPIC_API_KEY"));
    }

    #[test]
    fn local_openai_models_body_requires_a_non_empty_model_id() {
        assert!(parse_local_openai_models_body(r#"{"data":[{"id":"spark-qwen"}]}"#).is_ok());

        assert_eq!(
            parse_local_openai_models_body(r#"{"data":[{"id":""}]}"#),
            Err(
                "the local-openai endpoint returned a /models response with no usable model id"
                    .to_owned()
            )
        );

        assert_eq!(
            parse_local_openai_models_body(r#"{"data":[]}"#),
            Err(
                "the local-openai endpoint returned a /models response with no usable model id"
                    .to_owned()
            )
        );

        assert_eq!(
            parse_local_openai_models_body("not json"),
            Err(
                "the local-openai endpoint returned a /models response that is not valid JSON: \
                 expected ident at line 1 column 2"
                    .to_owned()
            )
        );
    }

    #[test]
    fn local_openai_models_body_rejects_fallback_shapes_and_whitespace_ids() {
        let no_id = Err(
            "the local-openai endpoint returned a /models response with no usable model id"
                .to_owned(),
        );

        assert_eq!(
            parse_local_openai_models_body(r#"{"models":[{"id":"spark-qwen"}]}"#),
            no_id
        );
        assert_eq!(
            parse_local_openai_models_body(r#"{"data":[{"name":"spark-qwen"}]}"#),
            no_id
        );
        assert_eq!(
            parse_local_openai_models_body(r#"{"data":[{"id":"   "}]}"#),
            no_id
        );
    }

    #[test]
    fn opencode_go_validation_uses_the_configured_pi_request_shape() {
        let body = opencode_go_validation_body("synthetic-alpha");

        assert_eq!(body["model"], "synthetic-alpha");
        assert_eq!(body["max_output_tokens"], 16);
        assert_eq!(body["stream"], false);
        assert_eq!(body["store"], false);
        assert!(body.get("session_id").is_none());
        assert_eq!(body["input"][0]["content"][0]["type"], "input_text");
    }

    #[test]
    fn opencode_go_validation_follows_provider_applicable_configuration() {
        assert_eq!(
            opencode_go_validation_model(Some("opencode-go/synthetic-alpha")),
            Ok("synthetic-alpha")
        );
        assert_eq!(
            opencode_go_validation_model(Some("opencode-go/synthetic-beta")),
            Ok("synthetic-beta")
        );

        for configured in [
            None,
            Some("local-lab/synthetic-alpha"),
            Some("opencode-go/"),
        ] {
            let error = opencode_go_validation_model(configured).unwrap_err();
            assert!(error.contains("unverified"), "{error}");
            assert!(
                error.contains("No authenticated request was made"),
                "{error}"
            );
            assert!(error.contains("nothing was banked"), "{error}");
            assert!(!error.contains("API key is invalid"), "{error}");
        }
    }

    #[test]
    fn opencode_go_model_rejection_does_not_blame_the_credential() {
        for status in [400, 403, 404, 422] {
            let error = api_key_status_error(
                "opencode-go",
                Some("opencode-go/synthetic-alpha"),
                status,
                "model unavailable",
                "fixture-host",
            );
            assert!(
                error.contains("may be a model or access rejection"),
                "{error}"
            );
            assert!(
                error.contains("did not establish that the API key is invalid"),
                "{error}"
            );
            assert!(!error.contains("API key was rejected"), "{error}");
        }

        let invalid = api_key_status_error(
            "opencode-go",
            Some("opencode-go/synthetic-alpha"),
            401,
            "invalid token",
            "fixture-host",
        );
        assert!(invalid.contains("API key was rejected"), "{invalid}");
    }

    #[test]
    fn claude_login_uses_only_the_executable_bound_to_the_lease() {
        for value in [serde_json::Value::Null, serde_json::json!("claude")] {
            let ready = serde_json::json!({"claudeExecutable": value});
            assert!(native_claude_executable(&ready).is_err());
        }

        let ready = serde_json::json!({"claudeExecutable": "/fixture/tool chain/claude"});
        assert_eq!(
            native_claude_executable(&ready),
            Ok(Path::new("/fixture/tool chain/claude"))
        );
    }

    #[test]
    fn native_onboarding_source_only_marks_claude_subscriptions() {
        assert_eq!(
            native_onboard_source("anthropic", "subscription"),
            Some("nativeCli")
        );
        assert_eq!(native_onboard_source("anthropic", "apiKey"), None);
        assert_eq!(native_onboard_source("openai", "subscription"), None);
    }

    /// Cursor's documented user-key probe is GET /v0/me with the key as the
    /// Basic-auth username and an empty password. The old /v1/me Bearer probe
    /// returned the same 401 body for several invalid shapes, so a generic 401
    /// fixture could not detect this request-shape regression.
    #[test]
    fn a_cursor_api_key_uses_the_documented_basic_auth_probe() {
        let (url, (name, value)) = cursor_api_key_probe("cur-test-key");

        assert_eq!(url, "https://api.cursor.com/v0/me");
        assert_eq!(name, "authorization");
        assert_eq!(value, "Basic Y3VyLXRlc3Qta2V5Og==");
        assert!(!value.contains("Bearer"));
    }

    #[test]
    fn an_api_key_network_timeout_is_not_reported_as_lease_expiry_or_rejection() {
        let message = unvalidated_api_key("openai", "network operation timed out", "node-c");

        assert!(message.contains("could not reach openai"), "{message}");
        assert!(message.contains("timed out"), "{message}");
        assert!(message.contains("Nothing was banked"), "{message}");
        assert!(!message.contains("lease expired"), "{message}");
        assert!(!message.contains("rejected"), "{message}");
    }

    /// The actual filename emitted by Rust must be one the Elixir gateway accepts.
    /// Testing each language's hard-coded belief separately missed this contract.
    #[test]
    fn an_anthropic_api_key_stages_a_filename_the_gateway_accepts() {
        use std::os::unix::fs::PermissionsExt;

        let staging = std::env::temp_dir().join(format!(
            "tightbeam-api-key-stage-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = fs::remove_dir_all(&staging);
        fs::create_dir_all(&staging).unwrap();

        bank_anthropic_api_key(staging.to_str().unwrap(), "sk-ant-api03-test").unwrap();

        let entries = fs::read_dir(&staging)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(
            entries.len(),
            1,
            "the ceremony must stage exactly one credential"
        );
        let filename = &entries[0];
        let gateway = include_str!("../../lib/tightbeam/credentials.ex");
        assert!(
            gateway.contains(&format!("File.read(Path.join(path, \"{filename}\"))")),
            "Rust staged {filename}, but the Elixir gateway does not read that filename"
        );

        let staged = staging.join(filename);
        assert_eq!(fs::read_to_string(&staged).unwrap(), "sk-ant-api03-test");
        let mode = fs::metadata(&staged).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        let _ = fs::remove_dir_all(&staging);
    }

    /// The same cross-language contract for cursor: the bare key is staged at
    /// 0600 under a filename the Elixir gateway's `staged_credential(:cursor, _)`
    /// reads. Cursor has no CLI login, so this direct stage IS the ceremony's
    /// whole banking leg — if the filename drifts from the gateway's, the key is
    /// staged where nothing installs it and onboarding fails silently.
    #[test]
    fn a_cursor_api_key_stages_a_filename_the_gateway_accepts() {
        use std::os::unix::fs::PermissionsExt;

        let staging = std::env::temp_dir().join(format!(
            "tightbeam-api-key-stage-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = fs::remove_dir_all(&staging);
        fs::create_dir_all(&staging).unwrap();

        bank_cursor_api_key(staging.to_str().unwrap(), "cur-test-key").unwrap();

        let entries = fs::read_dir(&staging)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(
            entries.len(),
            1,
            "the ceremony must stage exactly one credential"
        );
        let filename = &entries[0];
        let gateway = include_str!("../../lib/tightbeam/credentials.ex");
        assert!(
            gateway.contains(&format!("File.read(Path.join(path, \"{filename}\"))")),
            "Rust staged {filename}, but the Elixir gateway does not read that filename"
        );

        let staged = staging.join(filename);
        assert_eq!(fs::read_to_string(&staged).unwrap(), "cur-test-key");
        let mode = fs::metadata(&staged).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        let _ = fs::remove_dir_all(&staging);
    }

    #[test]
    fn an_opencode_go_key_stages_native_pi_auth_without_an_argv_secret() {
        use std::os::unix::fs::PermissionsExt;

        let staging = std::env::temp_dir().join(format!(
            "tightbeam-opencode-go-stage-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = fs::remove_dir_all(&staging);
        fs::create_dir_all(&staging).unwrap();

        bank_opencode_go_api_key(staging.to_str().unwrap(), "fixture-go-key").unwrap();

        let staged = staging.join("auth.json");
        let decoded: serde_json::Value =
            serde_json::from_slice(&fs::read(&staged).unwrap()).unwrap();
        assert_eq!(
            decoded,
            serde_json::json!({
                "opencode-go": {"type": "api_key", "key": "fixture-go-key"}
            })
        );
        let mode = fs::metadata(&staged).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        let gateway = include_str!("../../lib/tightbeam/credentials.ex");
        assert!(gateway.contains("staged_credential(:opencode_go"));
        assert!(gateway.contains("Path.join(path, \"auth.json\")"));

        let _ = fs::remove_dir_all(&staging);
    }

    #[test]
    fn fixture_provider_materializes_its_staged_credential() {
        let staging =
            std::env::temp_dir().join(format!("tightbeam-fixture-provider-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&staging);
        std::fs::create_dir_all(&staging).unwrap();
        let endpoint = Endpoint {
            base: "https://ceremony.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(1_800),
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::Session,
            send: &|_, _, _| Ok(None),
            provider: "fixture-provider",
            machine: None,
            owner_user_id: None,
        };

        assert_eq!(
            run_provider_onboarding("fixture-provider", staging.to_str().unwrap(), &ceremony),
            Ok(())
        );
        assert_eq!(
            std::fs::read_to_string(staging.join("fixture.json")).unwrap(),
            "fixture-provider-credential"
        );

        std::fs::remove_dir_all(staging).unwrap();
    }

    #[test]
    fn a_ceremony_outliving_its_lease_is_killed_with_its_whole_group() {
        // The stub forks a GRANDCHILD and records its pid, so this asserts the whole group
        // died rather than just the process we spawned. A wrapper that killed only its
        // direct child would leave the grandchild behind: `script` would exit while
        // `claude setup-token` kept running.
        let marker = std::env::temp_dir().join(format!(
            "tightbeam-ceremony-watchdog-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_file(&marker);

        let mut command = ProcessCommand::new("sh");
        command
            .args([
                "-c",
                &format!(
                    "sleep 300 & printf '%s' \"$!\" > '{}'; wait",
                    marker.display()
                ),
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());

        let error = run_bounded(
            command,
            "a stub ceremony",
            Instant::now() + Duration::from_secs(1),
            None,
        )
        .unwrap_err();

        // Named, not merely "timed out": an operator has to know what was killed on their
        // terminal.
        assert!(error.contains("a stub ceremony"), "unnamed: {error}");
        assert!(error.contains("process group"), "no group named: {error}");

        // Absence from the process table, not elapsed time. A clock assertion under
        // parallel test load fails toward a false PASS, which is the shape tracked in #86.
        let grandchild = std::fs::read_to_string(&marker).unwrap_or_default();
        let _ = std::fs::remove_file(&marker);
        assert!(
            !grandchild.is_empty(),
            "the stub never recorded a grandchild"
        );

        // A failed `ps` spawn means this test learned NOTHING about the grandchild, and
        // "learned nothing" must not collapse into the answer this assertion wants. The
        // `unwrap_or(false)` here read a spawn failure as "not alive" and passed green —
        // under load, where a spawn is most likely to fail, is exactly when the swallow
        // fires. Same principle as the forged `child exit:` line in #43: a channel that
        // cannot report must not be allowed to report success.
        let alive = ProcessCommand::new("ps")
            .args(["-o", "pid=", "-p", grandchild.trim()])
            .output()
            .map(|out| !out.stdout.trim_ascii().is_empty())
            .expect("could not determine whether the grandchild is alive: `ps` did not run");
        assert!(!alive, "grandchild {grandchild} outlived the group kill");
    }

    /// Codex uses the pipe-backed bounded runner rather than the Anthropic pty runner.
    /// Its signal has to retain the same interrupted classification all the way through
    /// onboarding while still releasing the exact lease created by `begin`.
    #[test]
    fn term_during_codex_onboarding_cancels_its_exact_lease_and_keeps_the_interrupt() {
        const INNER: &str = "TIGHTBEAM_CODEX_SIGNAL_INNER";
        const MARKER: &str = "TIGHTBEAM_CODEX_SIGNAL_MARKER";
        const STAGING: &str = "TIGHTBEAM_CODEX_SIGNAL_STAGING";
        const CANCEL: &str = "TIGHTBEAM_CODEX_SIGNAL_CANCEL";

        if let Ok(scenario) = std::env::var(INNER) {
            let marker = std::env::var(MARKER).expect("outer supplied marker");
            let staging = std::env::var(STAGING).expect("outer supplied staging path");
            let cancel = std::env::var(CANCEL).expect("outer supplied cancel marker");
            let endpoint = Endpoint {
                base: "http://signal-fixture.invalid".to_owned(),
                token: "signal-fixture-token".to_owned(),
                origin: crate::dispatch::Origin::Provisioned,
            };
            let cancellations = std::cell::Cell::new(0);
            let result = onboard(
                &Identity::User("signal-fixture".to_owned()),
                "openai",
                false,
                false,
                None,
                None,
                &endpoint,
                |endpoint, spec, deadline| {
                    let request: serde_json::Value = serde_json::from_str(&spec.body_json).unwrap();
                    match request
                        .pointer("/params/phase")
                        .and_then(serde_json::Value::as_str)
                    {
                        Some("begin") => Ok(Some(serde_json::json!({
                            "stagingPath": staging,
                            "leaseId": "signal-fixture-lease",
                            "leaseTtlMs": 300_000
                        }))),
                        Some("cancel") => {
                            let lease = request
                                .pointer("/params/leaseId")
                                .and_then(serde_json::Value::as_str)
                                .expect("cancel must identify the lease from begin");
                            assert!(
                                deadline.is_some(),
                                "cancellation uses the ceremony deadline"
                            );
                            cancellations.set(cancellations.get() + 1);
                            fs::write(&cancel, lease).unwrap();
                            if scenario == "expired" {
                                return dispatch::send_to_with_deadline(
                                    endpoint,
                                    spec,
                                    Some(Instant::now() - Duration::from_secs(1)),
                                );
                            }
                            let diagnostic = match scenario.as_str() {
                                "transport" => serde_json::json!({"ok": false, "error": {
                                    "code": "transport_failed", "kind": "ConnectionFailed",
                                    "message": "private-cancellation-marker"
                                }}),
                                "gateway" => serde_json::json!({"ok": false, "httpStatus": 409,
                                    "error": {"code": "lease_conflict",
                                              "message": "private-cancellation-marker"}
                                }),
                                "unreadable" => serde_json::json!({"ok": false, "httpStatus": 200,
                                    "error": {"code": "response_unreadable",
                                              "message": "private-cancellation-marker"}
                                }),
                                "undecodable" => serde_json::json!({"ok": false, "httpStatus": 200,
                                    "error": {"code": "response_undecodable",
                                              "body": "private-cancellation-marker"}
                                }),
                                _ => panic!("unexpected cancellation scenario"),
                            };
                            Err(format!("private-cancellation-marker\n{diagnostic}"))
                        }
                        phase => panic!("unexpected onboarding phase: {phase:?}"),
                    }
                },
                |_, _| Ok(None),
            );
            let error = result.expect_err("TERM must abort codex onboarding");
            assert_eq!(
                error,
                "codex device-code login was interrupted by signal 15"
            );
            assert_eq!(cancellations.get(), 1);
            assert!(!std::path::Path::new(&staging).exists());
            assert!(std::path::Path::new(&marker).exists());
            return;
        }

        for (scenario, expected) in [
            ("transport", "(ConnectionFailed): gateway transport failed"),
            ("gateway", "(HTTP): gateway returned status 409"),
            (
                "expired",
                "(lease_expired): onboarding lease expired before cancellation was confirmed",
            ),
            (
                "unreadable",
                "(response_unreadable): could not read the gateway response",
            ),
            (
                "undecodable",
                "(response_undecodable): could not decode the gateway response",
            ),
        ] {
            let root = std::env::temp_dir().join(format!(
                "tightbeam-codex-signal-{}-{:?}",
                std::process::id(),
                std::thread::current().id()
            ));
            let marker = root.join("descendant.pid");
            let staging = root.join("staging");
            let cancel = root.join("cancel-entered");
            let bin = root.join("bin");
            fs::create_dir_all(&staging).unwrap();
            fs::create_dir_all(&bin).unwrap();
            let codex = bin.join("codex");
            // Keep the owned group signalable through the graceful cleanup window.
            // Otherwise the forwarded TERM can empty it before settle's TERM/KILL pass,
            // which Darwin may report as EPERM.
            fs::write(
                &codex,
                format!(
                    "#!/bin/sh\ntrap '' TERM\nsleep 300 & printf '%s' \"$!\" > '{}'\nwait\n",
                    marker.display()
                ),
            )
            .unwrap();
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&codex, fs::Permissions::from_mode(0o755)).unwrap();
            let mut inner = ProcessCommand::new(std::env::current_exe().unwrap());
            inner
            .args([
                "--exact",
                "ceremonies::tests::term_during_codex_onboarding_cancels_its_exact_lease_and_keeps_the_interrupt",
                "--nocapture",
            ])
            .env(INNER, scenario)
            .env(MARKER, &marker)
            .env(STAGING, &staging)
            .env(CANCEL, &cancel)
            .env("TIGHTBEAM_MACHINE", "signal-fixture-host")
            .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
            let mut inner = inner.spawn().unwrap();

            let ready_by = Instant::now() + Duration::from_secs(5);
            let grandchild_pid = loop {
                assert!(
                    Instant::now() < ready_by,
                    "codex fixture did not publish a valid descendant PID before readiness deadline"
                );
                if let Ok(contents) = fs::read_to_string(&marker) {
                    if let Ok(pid) = contents.trim().parse::<libc::pid_t>() {
                        if pid > 0 {
                            assert!(
                                Instant::now() < ready_by,
                                "codex fixture did not publish a valid descendant PID before readiness deadline"
                            );
                            break pid;
                        }
                    }
                }
                thread::sleep(
                    Duration::from_millis(10)
                        .min(ready_by.saturating_duration_since(Instant::now())),
                );
            };
            assert_eq!(
                unsafe { libc::kill(inner.id() as libc::pid_t, libc::SIGTERM) },
                0
            );

            let mut stderr = inner.stderr.take().unwrap();
            let drain = thread::spawn(move || {
                let mut discarded = Vec::new();
                let _ = stderr.read_to_end(&mut discarded);
                discarded
            });
            let exit_by = Instant::now() + Duration::from_secs(5);
            let mut status = None;
            while status.is_none() && Instant::now() < exit_by {
                status = inner.try_wait().unwrap();
                thread::sleep(Duration::from_millis(10));
            }
            let required_kill = status.is_none();
            if required_kill {
                assert_eq!(
                    unsafe { libc::kill(inner.id() as libc::pid_t, libc::SIGKILL) },
                    0
                );
                let _ = inner.wait();
            }
            let stderr = String::from_utf8_lossy(&drain.join().unwrap()).into_owned();

            let mut alive = unsafe { libc::kill(grandchild_pid, 0) } == 0
                || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH);
            // Keep descendant cleanup inside the same five-second deadline used for the
            // inner process; SIGKILL can complete just after its group leader is reaped.
            while alive && Instant::now() < exit_by {
                thread::sleep(Duration::from_millis(10));
                alive = unsafe { libc::kill(grandchild_pid, 0) } == 0
                    || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH);
            }
            let canceled_lease = fs::read_to_string(&cancel).ok();
            let staging_survived = staging.exists();
            let _ = fs::remove_dir_all(&root);

            assert!(
                !required_kill,
                "TERM did not promptly exit codex onboarding; canceled_lease={canceled_lease:?}, \
             staging={staging_survived}, descendant_alive={alive}"
            );
            assert!(
                status
                    .expect("promptly exited inner test must have a status")
                    .success(),
                "the inner interrupted-reason assertion failed; stderr={stderr:?}"
            );
            assert_eq!(
                canceled_lease.as_deref(),
                Some("signal-fixture-lease"),
                "TERM did not cancel the lease returned by begin"
            );
            assert!(!alive, "codex descendant {grandchild_pid} survived TERM");
            assert!(!staging_survived, "TERM left codex staging behind");
            assert!(stderr.contains(expected), "{stderr}");
            assert!(!stderr.contains("private-cancellation-marker"));
            assert!(!stderr.contains("signal-fixture-lease"));
        }
    }

    /// A child that never reads the key it was handed used to own the lease.
    ///
    /// `codex login --with-api-key` reads its stdin, so this never bit in production --
    /// but the write that fed it was blocking and unbounded, so a codex that stopped
    /// reading (wedged, or stopped against the terminal) held this process for as long as
    /// it liked, with the operator's key in a pipe. The payload is larger than any pipe
    /// buffer so the write CANNOT complete: the deadline is the only thing that can end it.
    #[test]
    fn a_child_that_never_reads_its_key_cannot_outlive_the_lease() {
        let mut command = ProcessCommand::new("/bin/sh");
        command
            .args(["-c", "sleep 5"])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let key = vec![b'k'; 1 << 20];
        let started = Instant::now();

        let error = run_bounded(
            command,
            "a ceremony that never reads its key",
            Instant::now() + Duration::from_millis(200),
            Some(&key),
        )
        .unwrap_err();

        assert!(error.contains("onboarding lease expired"), "{error}");
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "the blocking write held the lease for {:?}",
            started.elapsed()
        );
    }

    /// codex reporting success is not codex having produced a credential.
    ///
    /// Measured, not supposed: `codex login --device-auth` (codex-cli 0.146.0) exits ZERO
    /// 0.00s after a terminal ctrl-c and writes nothing, because cancelling is a normal
    /// exit for it. The staging directory it leaves behind holds `log/` and `tmp/` and no
    /// credential, which is what this fixture reproduces. Before this check the leg
    /// returned Ok and the gateway was the first thing to notice, reporting
    /// `device_auth_failed` for an operator who had simply changed their mind.
    #[test]
    fn a_codex_leg_that_exits_zero_without_a_credential_is_a_failure() {
        let staging = std::env::temp_dir().join(format!(
            "tightbeam-codex-artifact-{}-{:?}",
            std::process::id(),
            thread::current().id()
        ));
        let _ = fs::remove_dir_all(&staging);
        // What a cancelled device-code login actually leaves behind.
        fs::create_dir_all(staging.join("log")).unwrap();
        fs::create_dir_all(staging.join("tmp")).unwrap();
        let staging_path = staging.display().to_string();

        let exited_zero = ProcessCommand::new("/bin/sh")
            .args(["-c", "exit 0"])
            .status()
            .unwrap();

        let error =
            codex_staged_a_credential(exited_zero, &staging_path, "OpenAI device-code onboarding")
                .unwrap_err();
        assert!(error.contains("wrote no credential"), "{error}");
        assert!(
            error.contains("cancelled"),
            "the likely cause is unnamed: {error}"
        );
        assert!(error.contains("Nothing was banked"), "{error}");
        assert!(
            error.contains("auth.json"),
            "the path looked for is unnamed: {error}"
        );

        // An empty file is not a credential either, and says which of the two it was.
        fs::write(staging.join("auth.json"), b"").unwrap();
        let empty =
            codex_staged_a_credential(exited_zero, &staging_path, "OpenAI device-code onboarding")
                .unwrap_err();
        assert!(empty.contains("empty credential file"), "{empty}");

        // The name is the one the gateway installs from -- credentials.ex staged_path/2.
        fs::write(staging.join("auth.json"), b"{\"tokens\":{}}").unwrap();
        assert_eq!(
            codex_staged_a_credential(exited_zero, &staging_path, "OpenAI device-code onboarding"),
            Ok(())
        );

        // A non-zero exit still reports the STATUS. The artifact check must not take over
        // the message for a failure the exit code already explained.
        let exited_three = ProcessCommand::new("/bin/sh")
            .args(["-c", "exit 3"])
            .status()
            .unwrap();
        let failed =
            codex_staged_a_credential(exited_three, &staging_path, "OpenAI device-code onboarding")
                .unwrap_err();
        assert!(failed.contains("failed: exit status: 3"), "{failed}");
        assert!(!failed.contains("cancelled"), "{failed}");

        let _ = fs::remove_dir_all(&staging);
    }

    #[test]
    fn an_expired_ceremony_gets_term_grace_before_kill() {
        let marker = std::env::temp_dir().join(format!(
            "tightbeam-ceremony-term-grace-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_file(&marker);

        let mut command = ProcessCommand::new("sh");
        command
            .args([
                "-c",
                &format!(
                    "trap 'printf term > \"{}\"; exit 0' TERM; while :; do sleep 1; done",
                    marker.display()
                ),
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());

        let error = run_bounded(
            command,
            "a TERM-aware stub ceremony",
            Instant::now() + Duration::from_millis(500),
            None,
        )
        .unwrap_err();

        assert!(error.contains("onboarding lease expired"), "{error}");
        let handled = std::fs::read_to_string(&marker).unwrap_or_default();
        let _ = std::fs::remove_file(&marker);
        assert_eq!(
            handled, "term",
            "SIGKILL arrived before the contained process handled SIGTERM"
        );
    }

    /// The `onboard-delivery-openai-*.json` files present in `dir` right now.
    ///
    /// `emit_delivery` writes a 0600 delivery file into the current directory (the crate root
    /// under `cargo test`). The teed-drive test below snapshots this set before and after so it
    /// removes only what it created, never a neighbour test's artifact.
    fn openai_delivery_files(dir: &std::path::Path) -> std::collections::HashSet<PathBuf> {
        fs::read_dir(dir)
            .into_iter()
            .flatten()
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| {
                path.file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| {
                        name.starts_with("onboard-delivery-openai-") && name.ends_with(".json")
                    })
            })
            .collect()
    }

    /// The teed OpenAI drive delivers MID-RUN, end to end through the real loop.
    ///
    /// This is the seam an independent review flagged as unproven: real device-auth bytes had
    /// never been driven through the LIVE tee -- `supervise_teed` -> `attend_teed` ->
    /// `tee_pump` -> `extract_codex_device` -> `emit_delivery` -> operator wake. The pure
    /// extraction is unit-tested against this same fixture in `onboard_emit`; this proves the
    /// drive reaches it while the child still runs. A `/bin/sh` stub replays the real codex
    /// 0.146.0 device-auth capture to its (piped, teed) stdout, then sleeps briefly and exits
    /// 0 -- so the delivery must fire BEFORE the child exits, and the drive must still return
    /// the child's status.
    #[test]
    fn the_teed_openai_drive_emits_the_code_mid_run() {
        let fixture = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/codex-device-auth-0.146.0.txt"
        );

        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        let before = openai_delivery_files(&cwd);

        let mut command = ProcessCommand::new("/bin/sh");
        command
            .args(["-c", &format!("cat {fixture}; sleep 0.2; exit 0")])
            .stdin(Stdio::null())
            .stderr(Stdio::null());

        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let sent = std::cell::RefCell::new(Vec::<String>::new());
        let send = |_: &Endpoint, request: &RequestSpec, _: Option<Instant>| {
            sent.borrow_mut().push(request.body_json.clone());
            Ok(Some(serde_json::json!({ "wakeId": "w_test" })))
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(30),
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::User("nora".to_owned()),
            send: &send,
            provider: "openai",
            machine: Some("node-c"),
            owner_user_id: Some("nora".to_owned()),
        };

        let mut emitted = false;
        let mut buffer = Vec::<u8>::new();
        let status = supervise_teed(command, &ceremony, &mut emitted, &mut buffer).unwrap();

        // Clean up before any assertion can unwind and leak the crate-dir artifact.
        for path in openai_delivery_files(&cwd).difference(&before) {
            let _ = fs::remove_file(path);
        }

        assert!(
            status.success(),
            "the stub child exited non-zero: {status:?}"
        );
        assert!(emitted, "the teed drive never emitted the delivery mid-run");

        let sent = sent.into_inner();
        assert_eq!(sent.len(), 1, "expected exactly one wake, got {sent:?}");
        let body = &sent[0];
        assert!(body.contains(r#""verb":"wake""#), "{body}");
        assert!(body.contains(r#""userId":"nora""#), "{body}");
        // The real capture's code and URL, carried on the durable wake row.
        assert!(
            body.contains("VG6S-L35ON"),
            "code missing from wake: {body}"
        );
        assert!(
            body.contains("auth.openai.com/codex/device"),
            "url missing from wake: {body}"
        );
    }

    /// The full OpenAI onboarding leg delivers the device code and banks the credential.
    ///
    /// This drives the LITERAL `run_openai_onboarding` -- the entry an independent review named
    /// as unproven -- against a codex stub, so every hop runs as one behavior path: `harness_cli`
    /// (resolving the stub through the ceremony's harness catalog) -> `supervise_teed` ->
    /// `attend_teed` -> `tee_pump` -> `extract_codex_device` -> `emit_delivery` -> operator wake
    /// + `write_delivery_file` (0600) -> the structured line -> `codex_staged_a_credential`. The
    /// stub replays the real codex 0.146.0 device-auth capture to its teed stdout, then banks a
    /// non-empty `auth.json` into `$CODEX_HOME` and exits 0, so the delivery must fire mid-run AND
    /// the leg must return Ok. Asserting the delivery FILE's mode and contents -- not just the
    /// wake -- is what makes `write_delivery_file` a proven step of this path, not an inferred one.
    #[test]
    fn run_openai_onboarding_delivers_the_device_code_and_banks_the_credential() {
        use std::os::unix::fs::PermissionsExt;

        let fixture = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/codex-device-auth-0.146.0.txt"
        );

        // A private scratch root for this run: the staging CODEX_HOME the stub banks into, and the
        // stub script itself. Named from the clock + pid so parallel tests never collide.
        let unique = format!(
            "{}-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            std::process::id()
        );
        let root = std::env::temp_dir().join(format!("tightbeam-onboard-e2e-{unique}"));
        let staging = root.join("staging");
        fs::create_dir_all(&staging).unwrap();

        // The codex stub: replay the real capture to (teed) stdout, then bank a credential into
        // $CODEX_HOME and exit 0 -- exactly the success shape codex_staged_a_credential accepts.
        let stub = root.join("codex-stub.sh");
        fs::write(
            &stub,
            format!(
                "#!/bin/sh\ncat {fixture}\nsleep 0.2\nprintf '{{\"token\":\"banked\"}}' > \"$CODEX_HOME/auth.json\"\nexit 0\n"
            ),
        )
        .unwrap();
        fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();

        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let sent = std::cell::RefCell::new(Vec::<String>::new());
        let send = |_: &Endpoint, request: &RequestSpec, _: Option<Instant>| {
            sent.borrow_mut().push(request.body_json.clone());
            Ok(Some(serde_json::json!({ "wakeId": "w_test" })))
        };
        // The harness catalog points `codex` at the stub's absolute path; harness_cli resolves it
        // without touching the process PATH -- on_path joins each search dir with an absolute
        // binary and gets the absolute path back.
        let catalog = crate::harnesses::HarnessCatalog {
            harnesses: vec![crate::harnesses::HarnessProjection {
                satellite: true,
                providers: None,
                wire_name: "codex".to_owned(),
                install_package: "codex".to_owned(),
                cli_binary: stub.to_string_lossy().into_owned(),
                process_markers: vec![],
            }],
        };
        let load = |_: &Endpoint, _: Instant| Ok(Some(catalog.clone()));
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(30),
            load_harnesses: &load,
            identity: &Identity::User("nora".to_owned()),
            send: &send,
            provider: "openai",
            machine: Some("node-c"),
            owner_user_id: Some("nora".to_owned()),
        };

        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        let before = openai_delivery_files(&cwd);

        let result = run_openai_onboarding(staging.to_str().unwrap(), &ceremony);

        // Capture the delivery file's mode and contents, then clean it and the scratch root before
        // any assertion can unwind and leak an artifact into the crate dir.
        let fresh: Vec<PathBuf> = openai_delivery_files(&cwd)
            .difference(&before)
            .cloned()
            .collect();
        let file_evidence = fresh.first().map(|path| {
            let mode = fs::metadata(path).unwrap().permissions().mode() & 0o777;
            let body = fs::read_to_string(path).unwrap();
            (mode, body)
        });
        for path in &fresh {
            let _ = fs::remove_file(path);
        }
        let _ = fs::remove_dir_all(&root);

        result.expect("the full onboarding leg should bank the credential and return Ok");

        // The operator wake carried the real code and URL.
        let sent = sent.into_inner();
        assert_eq!(sent.len(), 1, "expected exactly one wake, got {sent:?}");
        let body = &sent[0];
        assert!(body.contains(r#""verb":"wake""#), "{body}");
        assert!(
            body.contains("VG6S-L35ON"),
            "code missing from wake: {body}"
        );
        assert!(
            body.contains("auth.openai.com/codex/device"),
            "url missing from wake: {body}"
        );

        // write_delivery_file wrote exactly one 0600 file carrying the same code and URL.
        assert_eq!(
            fresh.len(),
            1,
            "expected exactly one delivery file, got {fresh:?}"
        );
        let (mode, contents) = file_evidence.expect("the delivery file should exist");
        assert_eq!(mode, 0o600, "the delivery file must be private (0600)");
        assert!(
            contents.contains("VG6S-L35ON"),
            "code missing from delivery file: {contents}"
        );
        assert!(
            contents.contains("auth.openai.com/codex/device"),
            "url missing from delivery file: {contents}"
        );
    }

    /// The operator wake is bounded by the ceremony lease, and losing it does not lose the file.
    ///
    /// F1 (independent review of e75b8ce): `notify_operator` sent the wake with deadline `None`,
    /// so a hung gateway could make the notification outlive the very lease the watchdog
    /// enforces. This drives the real tee so `emit_delivery` -> `notify_operator` runs, records
    /// the deadline the send is handed, and fails that send the way a lease-expired hang would --
    /// proving both halves: the send carries `Some(ceremony.deadline)`, and the lost wake still
    /// leaves the 0600 file behind (loud degradation, not a sunk deliverable).
    #[test]
    fn the_operator_wake_is_bounded_by_the_ceremony_lease() {
        let fixture = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/codex-device-auth-0.146.0.txt"
        );

        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        let before = openai_delivery_files(&cwd);

        let mut command = ProcessCommand::new("/bin/sh");
        command
            .args(["-c", &format!("cat {fixture}; sleep 0.2; exit 0")])
            .stdin(Stdio::null())
            .stderr(Stdio::null());

        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let deadline = Instant::now() + Duration::from_secs(30);
        // Record the deadline each send is handed, and fail the send as a hung gateway would once
        // its lease elapsed, so the fallback (file + stdout) is exercised at the same time.
        let seen: std::cell::RefCell<Vec<Option<Instant>>> = std::cell::RefCell::new(Vec::new());
        let send = |_: &Endpoint,
                    _request: &RequestSpec,
                    d: Option<Instant>|
         -> Result<Option<serde_json::Value>, String> {
            seen.borrow_mut().push(d);
            Err("gateway request refused because the onboarding lease expired".to_owned())
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline,
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::User("nora".to_owned()),
            send: &send,
            provider: "openai",
            machine: Some("node-c"),
            owner_user_id: Some("nora".to_owned()),
        };

        let mut emitted = false;
        let mut buffer = Vec::<u8>::new();
        let status = supervise_teed(command, &ceremony, &mut emitted, &mut buffer).unwrap();

        // Capture whether the file survived, then clean up before any assertion can unwind.
        let fresh: Vec<PathBuf> = openai_delivery_files(&cwd)
            .difference(&before)
            .cloned()
            .collect();
        let file_written = !fresh.is_empty();
        for path in &fresh {
            let _ = fs::remove_file(path);
        }

        assert!(
            status.success(),
            "the stub child exited non-zero: {status:?}"
        );
        assert!(
            emitted,
            "the drive should have emitted the delivery mid-run"
        );
        let seen = seen.into_inner();
        assert_eq!(
            seen.len(),
            1,
            "expected exactly one wake send, got {seen:?}"
        );
        // F1: the wake carries the ceremony lease, never an unbounded None.
        assert_eq!(
            seen[0],
            Some(deadline),
            "the operator wake must be bounded by the ceremony deadline"
        );
        // The lost wake did not sink the local copy: loud degradation, file still written.
        assert!(
            file_written,
            "the delivery file must survive a failed/hung wake"
        );
    }

    /// F2: a fresh delivery file is created private (0600).
    #[test]
    fn a_fresh_delivery_file_is_created_private_0600() {
        use std::os::unix::fs::PermissionsExt;
        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        // A distinctive minted timestamp so the name cannot clash with a real delivery file.
        let minted = 1_700_000_000_000 + std::process::id() as i64;
        let path = cwd.join(format!("onboard-delivery-openai-{minted}.json"));
        let _ = fs::remove_file(&path);

        let written = write_delivery_file("openai", minted, "{\"x\":1}");

        let mode = fs::metadata(&path)
            .ok()
            .map(|meta| meta.permissions().mode() & 0o777);
        let _ = fs::remove_file(&path);

        assert!(written.is_some(), "a fresh name must be written");
        assert_eq!(
            mode,
            Some(0o600),
            "a fresh delivery file must be created 0600"
        );
    }

    /// F2 (independent review of e75b8ce): the claimed 0600 file could be 0644.
    ///
    /// `create(true).truncate(true).mode(0o600)` honored the mode only on creation, so writing
    /// over an existing name kept that file's old, possibly world-readable mode -- the reviewer's
    /// repro pre-seeded a 0644 file and the pairing code landed at 0644. `create_new` refuses the
    /// collision loudly instead, so the secret is never written into a non-private file.
    #[test]
    fn an_existing_delivery_name_is_refused_not_silently_reused() {
        use std::os::unix::fs::PermissionsExt;
        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        let minted = 1_700_000_000_001 + std::process::id() as i64;
        let path = cwd.join(format!("onboard-delivery-openai-{minted}.json"));

        // Pre-seed the exact target name as a world-readable file with prior contents.
        fs::write(&path, "PRIOR").unwrap();
        fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();

        let written = write_delivery_file("openai", minted, "{\"secret\":\"VG6S-L35ON\"}");

        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        let contents = fs::read_to_string(&path).unwrap();
        let _ = fs::remove_file(&path);

        assert_eq!(
            written, None,
            "an existing name must be refused, not reused"
        );
        assert_eq!(mode, 0o644, "the pre-existing file must be left untouched");
        assert_eq!(
            contents, "PRIOR",
            "the secret must NOT be written into the world-readable file"
        );
    }

    /// F3 (independent review of e75b8ce): the raw-tail miss must survive vendor-wording drift.
    ///
    /// The integrated fallback used to fire only when the failed stream contained lowercase
    /// `device` or `one-time code` -- so a sign-in block whose wording drifted past both phrases
    /// (the exact case the fallback exists to survive) took no path and vanished. This drives a
    /// synthetic drifted block -- a parse miss carrying NEITHER phrase -- through the LITERAL
    /// `run_openai_onboarding`, and proves the raw tail still reaches the operator wake and the
    /// local file.
    #[test]
    fn a_drifted_sign_in_block_records_the_raw_tail_without_vendor_wording() {
        use std::os::unix::fs::PermissionsExt;
        // A plausible future codex format our extractor cannot parse (no "one-time code" marker)
        // and which contains neither phrase the old gate keyed on. Synthetic by necessity: it is
        // a format that does not exist yet -- the drift the fallback is built to survive.
        let drift = "To finish signing in, open https://auth.openai.com/activate and type the pairing key: WXYZ-1234";
        assert!(
            onboard_emit::extract_codex_device(drift).is_none(),
            "the drifted block must be a genuine parse miss"
        );
        assert!(
            !drift.contains("device") && !drift.contains("one-time code"),
            "the drifted block must lack the old gate's vendor phrases"
        );

        let unique = format!(
            "{}-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            std::process::id()
        );
        let root = std::env::temp_dir().join(format!("tightbeam-onboard-drift-{unique}"));
        let staging = root.join("staging");
        fs::create_dir_all(&staging).unwrap();

        // Emit the drifted block, then exit 0 banking NO credential -- a real miss.
        let stub = root.join("codex-stub.sh");
        fs::write(
            &stub,
            format!("#!/bin/sh\nprintf %s '{drift}'\nsleep 0.2\nexit 0\n"),
        )
        .unwrap();
        fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();

        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let sent = std::cell::RefCell::new(Vec::<String>::new());
        let send = |_: &Endpoint, request: &RequestSpec, _: Option<Instant>| {
            sent.borrow_mut().push(request.body_json.clone());
            Ok(Some(serde_json::json!({ "wakeId": "w_test" })))
        };
        let catalog = crate::harnesses::HarnessCatalog {
            harnesses: vec![crate::harnesses::HarnessProjection {
                satellite: true,
                providers: None,
                wire_name: "codex".to_owned(),
                install_package: "codex".to_owned(),
                cli_binary: stub.to_string_lossy().into_owned(),
                process_markers: vec![],
            }],
        };
        let load = |_: &Endpoint, _: Instant| Ok(Some(catalog.clone()));
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(30),
            load_harnesses: &load,
            identity: &Identity::User("nora".to_owned()),
            send: &send,
            provider: "openai",
            machine: Some("node-c"),
            owner_user_id: Some("nora".to_owned()),
        };

        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        let before = openai_delivery_files(&cwd);

        let result = run_openai_onboarding(staging.to_str().unwrap(), &ceremony);

        let fresh: Vec<PathBuf> = openai_delivery_files(&cwd)
            .difference(&before)
            .cloned()
            .collect();
        let file_body = fresh.first().map(|path| fs::read_to_string(path).unwrap());
        for path in &fresh {
            let _ = fs::remove_file(path);
        }
        let _ = fs::remove_dir_all(&root);

        // Sign-in did not complete (no credential banked) -- the leg fails loudly...
        assert!(
            result.is_err(),
            "a miss that banked no credential must not report success"
        );
        // ...but the deliverable was NOT lost: exactly one raw-tail wake carried the drifted block.
        let sent = sent.into_inner();
        assert_eq!(
            sent.len(),
            1,
            "expected exactly one raw-tail wake, got {sent:?}"
        );
        assert!(
            sent[0].contains("WXYZ-1234"),
            "raw tail missing the drifted code: {}",
            sent[0]
        );
        assert!(
            sent[0].contains("activate"),
            "raw tail missing the drifted url: {}",
            sent[0]
        );
        // The 0600 local copy carries it too.
        assert_eq!(
            fresh.len(),
            1,
            "expected exactly one delivery file, got {fresh:?}"
        );
        let file_body = file_body.expect("a delivery file must be written for the raw tail");
        assert!(
            file_body.contains("WXYZ-1234"),
            "raw tail missing from delivery file: {file_body}"
        );
    }

    /// The teed drive honors the lease exactly as `attend` does.
    ///
    /// A child that never exits is terminated when the lease expires -- promptly, and with
    /// nothing emitted -- so the tee cannot let a wedged codex outlive its lease. Pairs with
    /// `term_during_codex_onboarding_kills_the_tree_without_entering_cancel`, which already
    /// proves the interrupt path through this same drive against a real child.
    #[test]
    fn the_teed_openai_drive_expires_on_the_lease() {
        let mut command = ProcessCommand::new("/bin/sh");
        command
            .args(["-c", "sleep 5"])
            .stdin(Stdio::null())
            .stderr(Stdio::null());

        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_millis(200),
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::User("nora".to_owned()),
            send: &|_, _, _| panic!("a ceremony that emitted nothing must send no wake"),
            provider: "openai",
            machine: Some("node-c"),
            owner_user_id: Some("nora".to_owned()),
        };

        let mut emitted = false;
        let mut buffer = Vec::<u8>::new();
        let started = Instant::now();
        let error = supervise_teed(command, &ceremony, &mut emitted, &mut buffer).unwrap_err();

        assert!(
            error.to_string().contains("onboarding lease expired"),
            "{error}"
        );
        assert!(!emitted, "an expired ceremony should have emitted nothing");
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "the lease did not end the teed drive promptly: {:?}",
            started.elapsed()
        );
    }

    #[test]
    fn lease_deadline_starts_from_the_begin_reply() {
        let ready = serde_json::json!({"leaseTtlMs": 12_345});
        let now = Instant::now();

        assert_eq!(
            lease_deadline(&ready, now).duration_since(now),
            Duration::from_millis(12_345)
        );
        assert_eq!(
            lease_deadline(&serde_json::json!({}), now).duration_since(now),
            CEREMONY_FALLBACK_TIMEOUT
        );
    }

    #[test]
    fn a_failure_after_begin_sends_cancel_on_the_ceremony_deadline() {
        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let deadline = Instant::now() + Duration::from_secs(30);
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline,
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::Session,
            send: &|_, _, _| Ok(None),
            provider: "fixture-provider",
            machine: None,
            owner_user_id: None,
        };
        let sent = std::cell::RefCell::new(Vec::new());

        let reason = cancel_after_begin(
            &Identity::User("carla".to_owned()),
            "anthropic",
            "subscription",
            Some("worker"),
            Some("lease-7"),
            None,
            "malformed begin reply",
            &ceremony,
            &|_, request, request_deadline| {
                sent.borrow_mut()
                    .push((request.body_json.clone(), request_deadline));
                Ok(None)
            },
        );

        assert_eq!(reason, "malformed begin reply");
        let sent = sent.into_inner();
        assert_eq!(sent.len(), 1);
        assert!(sent[0].0.contains(r#""phase":"cancel""#), "{}", sent[0].0);
        assert!(
            sent[0].0.contains(r#""leaseId":"lease-7""#),
            "{}",
            sent[0].0
        );
        assert_eq!(sent[0].1, Some(deadline));
    }

    #[test]
    fn a_failed_cancel_stays_beside_the_failure_it_followed() {
        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(30),
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::Session,
            send: &|_, _, _| Ok(None),
            provider: "fixture-provider",
            machine: None,
            owner_user_id: None,
        };
        let cancel_failure = r#"{"code":"lease_unknown","status":404}"#;

        let reason = cancel_after_begin(
            &Identity::User("carla".to_owned()),
            "anthropic",
            "subscription",
            Some("worker"),
            Some("lease-7"),
            None,
            "malformed begin reply",
            &ceremony,
            &|_, _, _| Err(cancel_failure.to_owned()),
        );

        assert_eq!(reason, format!("malformed begin reply\n{cancel_failure}"));
    }

    #[test]
    fn owner_user_id_reads_the_begin_reply_field() {
        let present = serde_json::json!({ "stagingPath": "/s", "ownerUserId": "nora" });
        assert_eq!(owner_user_id(&present), Some("nora".to_owned()));
        // Absent (an older gateway) or empty -> None, so the CLI degrades loudly.
        assert_eq!(
            owner_user_id(&serde_json::json!({ "stagingPath": "/s" })),
            None
        );
        assert_eq!(
            owner_user_id(&serde_json::json!({ "ownerUserId": "" })),
            None
        );
    }

    #[test]
    fn notify_operator_wakes_the_owner_with_the_code() {
        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let sent = std::cell::RefCell::new(Vec::<String>::new());
        let send = |_: &Endpoint, request: &RequestSpec, _: Option<Instant>| {
            sent.borrow_mut().push(request.body_json.clone());
            Ok(Some(serde_json::json!({ "wakeId": "w_test" })))
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(60),
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::User("nora".to_owned()),
            send: &send,
            provider: "openai",
            machine: Some("node-c"),
            owner_user_id: Some("nora".to_owned()),
        };
        let deliverable = Deliverable::DeviceCode {
            url: "https://auth.openai.com/codex/device".to_owned(),
            code: "VG6S-L35ON".to_owned(),
        };

        let notified = notify_operator(&ceremony, &deliverable, "node-c");

        assert_eq!(
            notified,
            Notified::Waked {
                user_id: "nora".to_owned(),
                wake_id: Some("w_test".to_owned()),
            }
        );
        let body = &sent.borrow()[0];
        assert!(body.contains(r#""verb":"wake""#), "{body}");
        assert!(body.contains(r#""userId":"nora""#), "{body}");
        // The wake row carries the code text itself -- it IS the durable delivery record.
        assert!(body.contains("VG6S-L35ON"), "{body}");
    }

    #[test]
    fn notify_operator_degrades_loudly_without_an_owner() {
        let endpoint = Endpoint {
            base: "http://gateway.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let send = |_: &Endpoint,
                    _: &RequestSpec,
                    _: Option<Instant>|
         -> Result<Option<serde_json::Value>, String> {
            panic!("no wake must be sent when there is no owner to notify")
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(60),
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::Session,
            send: &send,
            provider: "openai",
            machine: Some("node-c"),
            owner_user_id: None,
        };
        let deliverable = Deliverable::SignInUrl {
            url: "https://claude.ai/oauth/authorize".to_owned(),
        };

        let notified = notify_operator(&ceremony, &deliverable, "node-c");

        match notified {
            Notified::NotNotified { reason } => assert!(reason.contains("ownerUserId"), "{reason}"),
            other => panic!("expected NotNotified, got {other:?}"),
        }
    }

    #[test]
    fn an_undecodable_successful_begin_is_an_ordinary_response_error() {
        let error = crate::dispatch::parse_response(200, "not json").unwrap_err();

        assert!(error.contains("expected ident"), "{error}");
        assert!(!error.contains("lease may be pending"), "{error}");
    }

    #[test]
    fn an_expired_lease_refuses_before_spawning_the_ceremony() {
        let marker = std::env::temp_dir().join(format!(
            "tightbeam-expired-ceremony-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = fs::remove_file(&marker);
        let mut command = ProcessCommand::new("sh");
        command
            .args(["-c", &format!("touch '{}'", marker.display())])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());

        let error = run_bounded(
            command,
            "an expired stub ceremony",
            Instant::now() - Duration::from_millis(1),
            None,
        )
        .unwrap_err();

        assert!(error.contains("an expired stub ceremony"), "{error}");
        assert!(error.contains("lease already expired"), "{error}");
        assert!(
            !marker.exists(),
            "the child ran even though the lease was already expired"
        );
    }

    #[test]
    fn an_api_key_pipe_is_read_to_eof() {
        let mut reader = io::Cursor::new(b"  sk-test\n".to_vec());
        assert_eq!(read_api_key_from(&mut reader), Ok("sk-test".to_owned()));
    }

    #[test]
    fn validation_refuses_an_expired_lease_before_network_io() {
        for what in ["API-key validation", "setup-token validation"] {
            let error =
                validation_before_deadline(Instant::now() - Duration::from_millis(1), what, |_| {
                    panic!("expired validation performed network work")
                })
                .unwrap_err();
            assert!(error.contains(what), "{error}");
            assert!(error.contains("onboarding lease expired"), "{error}");
            assert!(error.contains("nothing was banked"), "{error}");
        }
    }

    #[test]
    fn a_network_failure_before_the_deadline_survives_the_lease_waiter() {
        let error = validation_before_deadline(
            Instant::now() + Duration::from_secs(1),
            "API-key validation",
            |_| Err("network operation timed out".to_owned()),
        )
        .unwrap_err();

        assert_eq!(error, "network operation timed out");
    }

    #[test]
    fn a_rejection_body_that_finishes_after_the_deadline_is_reported_as_expiry() {
        let error = validation_before_deadline(
            Instant::now() + Duration::from_millis(20),
            "API-key validation",
            |_| {
                thread::sleep(Duration::from_millis(100));
                Err("the API key was rejected".to_owned())
            },
        )
        .unwrap_err();

        assert!(error.contains("onboarding lease expired"), "{error}");
        assert!(!error.contains("rejected"), "{error}");
    }

    #[derive(Default)]
    struct FakeIo {
        logs: Vec<String>,
        warnings: Vec<String>,
        commands: Vec<(String, Vec<String>)>,
        responses: Vec<Result<String, ExecFailure>>,
        dispatched: Vec<String>,
        dispatch_responses: Vec<Result<Option<serde_json::Value>, String>>,
        executable: Option<PathBuf>,
    }

    impl CeremonyIo for FakeIo {
        fn log(&mut self, message: &str) {
            self.logs.push(message.to_owned());
        }

        fn warn(&mut self, message: &str) {
            self.warnings.push(message.to_owned());
        }

        fn exec(
            &mut self,
            file: &str,
            args: &[String],
            _timeout: Duration,
        ) -> Result<String, ExecFailure> {
            self.commands.push((file.to_owned(), args.to_vec()));
            if self.responses.is_empty() {
                Ok(String::new())
            } else {
                self.responses.remove(0)
            }
        }

        fn dispatch(&mut self, request: &RequestSpec) -> Result<Option<serde_json::Value>, String> {
            self.dispatched.push(request.body_json.clone());
            if self.dispatch_responses.is_empty() {
                Ok(None)
            } else {
                self.dispatch_responses.remove(0)
            }
        }

        fn current_exe(&self) -> Result<PathBuf, String> {
            Ok(self
                .executable
                .clone()
                .unwrap_or_else(|| PathBuf::from("/tmp/tightbeam")))
        }
    }

    #[derive(Default)]
    struct FakeReleaseAssetFetcher {
        assets: std::collections::HashMap<String, Vec<u8>>,
        calls: Vec<String>,
    }

    impl ReleaseAssetFetcher for FakeReleaseAssetFetcher {
        fn fetch(&mut self, tag: &str, name: &str) -> Result<Vec<u8>, String> {
            let key = format!("{tag}/{name}");
            self.calls.push(key.clone());
            self.assets
                .get(&key)
                .cloned()
                .ok_or_else(|| format!("fixture asset missing: {name}"))
        }
    }

    struct TestDirectory(PathBuf);

    impl TestDirectory {
        fn new(prefix: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "tightbeam-{prefix}-{}-{}",
                std::process::id(),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_nanos()
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TestDirectory {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    struct ReleaseFixture {
        _directory: TestDirectory,
        identity: ReleaseIdentity,
        package_name: String,
        binary_sha256: String,
        assets: std::collections::HashMap<String, Vec<u8>>,
    }

    fn test_release_fixture(
        binary: &[u8],
        os: &str,
        cpu: &str,
        commit: Option<&str>,
    ) -> ReleaseFixture {
        use std::os::unix::fs::PermissionsExt;

        let identity = ReleaseIdentity {
            version: env!("CARGO_PKG_VERSION").to_owned(),
            tag: format!("v{}+2476", env!("CARGO_PKG_VERSION")),
            commit: commit.map(str::to_owned).unwrap_or_else(|| "a".repeat(40)),
        };
        let package_name = release_package_name(&identity);
        let linux_name = format!(
            "tightbeam-{}-linux-x86_64-{}.tgz",
            identity.version,
            &identity.commit[..7]
        );
        let directory = TestDirectory::new("darwin-package");
        let package_root = directory.0.join("tightbeam");
        let binary_path = package_root.join("bin/tightbeam");
        fs::create_dir_all(binary_path.parent().unwrap()).unwrap();
        fs::write(&binary_path, binary).unwrap();
        fs::set_permissions(&binary_path, fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(
            package_root.join("package.json"),
            serde_json::to_vec(&serde_json::json!({
                "name": "tightbeam",
                "version": identity.version,
                "os": [os],
                "cpu": [cpu]
            }))
            .unwrap(),
        )
        .unwrap();
        fs::write(
            package_root.join("release-provenance.json"),
            serde_json::to_vec(&serde_json::json!({
                "format": "tightbeam-release-provenance/v1",
                "repository": RELEASE_REPOSITORY,
                "tag": identity.tag,
                "commit": identity.commit
            }))
            .unwrap(),
        )
        .unwrap();
        let archive_path = directory.0.join("darwin.tgz");
        let output = ProcessCommand::new("tar")
            .args([
                "-czf",
                archive_path.to_str().unwrap(),
                "-C",
                directory.0.to_str().unwrap(),
                "tightbeam",
            ])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let archive = fs::read(archive_path).unwrap();
        let package_sha256 = sha256_hex(&archive);
        let binary_sha256 = sha256_hex(binary);
        let checksums = format!(
            "{package_sha256}  {package_name}\n{}  {linux_name}\n",
            sha256_hex(b"linux package fixture")
        );
        let provenance = serde_json::to_vec(&serde_json::json!({
            "repository": RELEASE_REPOSITORY,
            "tag": identity.tag,
            "commit": identity.commit,
            "workflow": "ci.yml#release-assets",
            "assets": [package_name, linux_name],
            "checksums": "SHA256SUMS"
        }))
        .unwrap();
        let mut assets = std::collections::HashMap::new();
        assets.insert(
            format!("{}/release-provenance.json", identity.tag),
            provenance,
        );
        assets.insert(
            format!("{}/SHA256SUMS", identity.tag),
            checksums.into_bytes(),
        );
        assets.insert(format!("{}/{}", identity.tag, package_name), archive);
        ReleaseFixture {
            _directory: directory,
            identity,
            package_name,
            binary_sha256,
            assets,
        }
    }

    #[test]
    fn selects_only_the_darwin_asset_for_the_exact_local_release() {
        let fixture = test_release_fixture(b"candidate-darwin-cli", "darwin", "arm64", None);
        let mut fetcher = FakeReleaseAssetFetcher {
            assets: fixture.assets.clone(),
            ..FakeReleaseAssetFetcher::default()
        };

        let selected = fetch_verified_darwin_cli(&mut fetcher, &fixture.identity).unwrap();

        assert_eq!(selected.package_name, fixture.package_name);
        assert_eq!(selected.sha256, fixture.binary_sha256);
        assert_eq!(selected.version, env!("CARGO_PKG_VERSION"));
        assert_eq!(
            fetcher.calls,
            vec![
                format!("{}/release-provenance.json", fixture.identity.tag),
                format!("{}/SHA256SUMS", fixture.identity.tag),
                format!("{}/{}", fixture.identity.tag, fixture.package_name),
            ]
        );
        assert!(
            !fetcher
                .calls
                .iter()
                .any(|call| call.contains("linux-x86_64"))
        );
    }

    #[test]
    fn release_readers_ignore_additive_metadata_but_validate_consumed_fields() {
        let fixture = test_release_fixture(b"candidate-darwin-cli", "darwin", "arm64", None);
        let mut local = serde_json::json!({
            "format": "tightbeam-release-provenance/v1",
            "repository": RELEASE_REPOSITORY,
            "tag": fixture.identity.tag,
            "commit": fixture.identity.commit,
            "buildMetadata": {"runnerVersion": 2}
        });
        let parsed = parse_local_release_identity(&serde_json::to_vec(&local).unwrap()).unwrap();
        assert_eq!(parsed.commit, fixture.identity.commit);
        local["commit"] = serde_json::json!(17);
        assert!(parse_local_release_identity(&serde_json::to_vec(&local).unwrap()).is_err());

        let key = format!("{}/release-provenance.json", fixture.identity.tag);
        let mut published: serde_json::Value =
            serde_json::from_slice(&fixture.assets[&key]).unwrap();
        published["buildMetadata"] = serde_json::json!({"runnerVersion": 2});
        let validate = |value: &serde_json::Value| {
            validate_published_release(
                &serde_json::to_vec(value).unwrap(),
                &fixture.identity,
                &fixture.package_name,
            )
        };
        assert!(validate(&published).is_ok());
        published["workflow"] = serde_json::json!(false);
        assert!(validate(&published).is_err());
    }

    #[test]
    fn missing_wrong_release_wrong_platform_and_corrupt_assets_are_refused() {
        let valid = test_release_fixture(b"candidate-darwin-cli", "darwin", "arm64", None);

        let mut missing = FakeReleaseAssetFetcher {
            assets: valid.assets.clone(),
            ..FakeReleaseAssetFetcher::default()
        };
        missing
            .assets
            .remove(&format!("{}/{}", valid.identity.tag, valid.package_name));
        assert!(
            fetch_verified_darwin_cli(&mut missing, &valid.identity)
                .unwrap_err()
                .contains("fixture asset missing")
        );

        let mut wrong_release = FakeReleaseAssetFetcher {
            assets: valid.assets.clone(),
            ..FakeReleaseAssetFetcher::default()
        };
        let provenance_key = format!("{}/release-provenance.json", valid.identity.tag);
        let mut provenance: serde_json::Value =
            serde_json::from_slice(wrong_release.assets.get(&provenance_key).unwrap()).unwrap();
        provenance["commit"] = serde_json::Value::String("b".repeat(40));
        wrong_release
            .assets
            .insert(provenance_key, serde_json::to_vec(&provenance).unwrap());
        assert!(
            fetch_verified_darwin_cli(&mut wrong_release, &valid.identity)
                .unwrap_err()
                .contains("exact local release")
        );

        let wrong_platform = test_release_fixture(b"wrong-platform-cli", "linux", "x64", None);
        let mut wrong_platform_fetcher = FakeReleaseAssetFetcher {
            assets: wrong_platform.assets.clone(),
            ..FakeReleaseAssetFetcher::default()
        };
        assert!(
            fetch_verified_darwin_cli(&mut wrong_platform_fetcher, &wrong_platform.identity)
                .unwrap_err()
                .contains("not the matching Darwin arm64")
        );

        let mut corrupt = FakeReleaseAssetFetcher {
            assets: valid.assets.clone(),
            ..FakeReleaseAssetFetcher::default()
        };
        let package_key = format!("{}/{}", valid.identity.tag, valid.package_name);
        corrupt.assets.get_mut(&package_key).unwrap()[0] ^= 0xff;
        assert!(
            fetch_verified_darwin_cli(&mut corrupt, &valid.identity)
                .unwrap_err()
                .contains("SHA-256 mismatch")
        );
    }

    #[test]
    fn refresh_decision_preserves_newer_or_different_same_version_cli() {
        let target_sha = "a".repeat(64);
        assert_eq!(
            refresh_decision(&RemoteCliSnapshot::Missing, "0.1.9", &target_sha, None).unwrap(),
            RefreshDecision::Update
        );
        assert_eq!(
            refresh_decision(
                &RemoteCliSnapshot::Present {
                    version: "0.1.8".to_owned(),
                    sha256: "b".repeat(64),
                    build: None,
                },
                "0.1.9",
                &target_sha,
                None,
            )
            .unwrap(),
            RefreshDecision::Update
        );
        assert_eq!(
            refresh_decision(
                &RemoteCliSnapshot::Present {
                    version: "0.1.9".to_owned(),
                    sha256: target_sha.clone(),
                    build: None,
                },
                "0.1.9",
                &target_sha,
                None,
            )
            .unwrap(),
            RefreshDecision::AlreadyCurrent
        );
        assert!(
            refresh_decision(
                &RemoteCliSnapshot::Present {
                    version: "0.1.10".to_owned(),
                    sha256: "b".repeat(64),
                    build: None,
                },
                "0.1.9",
                &target_sha,
                None,
            )
            .unwrap_err()
            .contains("newer")
        );
        assert!(
            refresh_decision(
                &RemoteCliSnapshot::Present {
                    version: "0.1.9".to_owned(),
                    sha256: "b".repeat(64),
                    build: None,
                },
                "0.1.9",
                &target_sha,
                None,
            )
            .unwrap_err()
            .contains("different build digest")
        );

        // Same version, another binary: a release build decides by build number.
        let same_version = |build| RemoteCliSnapshot::Present {
            version: "0.1.9".to_owned(),
            sha256: "b".repeat(64),
            build,
        };
        assert_eq!(
            refresh_decision(&same_version(None), "0.1.9", &target_sha, Some(7393)).unwrap(),
            RefreshDecision::Update
        );
        assert_eq!(
            refresh_decision(&same_version(Some(7322)), "0.1.9", &target_sha, Some(7393)).unwrap(),
            RefreshDecision::Update
        );
        assert_eq!(
            refresh_decision(&same_version(Some(7393)), "0.1.9", &target_sha, Some(7393)).unwrap(),
            RefreshDecision::Keep(7393)
        );
        assert_eq!(
            refresh_decision(&same_version(Some(7400)), "0.1.9", &target_sha, Some(7393)).unwrap(),
            RefreshDecision::Keep(7400)
        );
    }

    #[test]
    fn build_marker_counts_only_for_the_binary_it_names() {
        let sha = "c".repeat(64);
        assert_eq!(
            marker_build(Some(&format!("v0.1.17+7322 {sha}")), &sha),
            Ok(Some(7322))
        );
        assert_eq!(
            marker_build(Some(&format!("v0.1.17+7322 {}", "d".repeat(64))), &sha),
            Ok(None)
        );
        assert_eq!(marker_build(None, &sha), Ok(None));
    }

    #[cfg(target_os = "macos")]
    fn promotion_test_sha256(path: &Path) -> String {
        let output = ProcessCommand::new("shasum")
            .args(["-a", "256"])
            .arg(path)
            .output()
            .unwrap();
        assert!(output.status.success());
        String::from_utf8(output.stdout)
            .unwrap()
            .split_whitespace()
            .next()
            .unwrap()
            .to_owned()
    }

    #[cfg(target_os = "macos")]
    fn make_executable(path: &Path) {
        use std::os::unix::fs::PermissionsExt;

        let mut permissions = fs::metadata(path).unwrap().permissions();
        permissions.set_mode(0o755);
        fs::set_permissions(path, permissions).unwrap();
    }

    #[cfg(target_os = "macos")]
    fn present_snapshot(path: &Path, version: &str) -> RemoteCliSnapshot {
        RemoteCliSnapshot::Present {
            version: version.to_owned(),
            sha256: promotion_test_sha256(path),
            build: None,
        }
    }

    #[cfg(target_os = "macos")]
    fn wait_for_test_file(path: &Path, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if path.exists() {
                return true;
            }
            thread::sleep(Duration::from_millis(10));
        }
        path.exists()
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn promotion_lock_serializes_competing_retries_through_the_destination_check() {
        use std::os::unix::fs::PermissionsExt;
        use std::os::unix::process::CommandExt;

        let directory = TestDirectory::new("satellite-promotion-race");
        let cli_bin = directory.0.join("bin");
        fs::create_dir_all(&cli_bin).unwrap();
        let destination = cli_bin.join("tightbeam");
        let stage_a = cli_bin.join(".tightbeam.update-newer");
        let stage_b = cli_bin.join(".tightbeam.update-older");
        let lock = cli_bin.join(".tightbeam-refresh.lock");
        fs::write(&destination, b"prior CLI").unwrap();
        fs::write(&stage_a, b"candidate A").unwrap();
        fs::write(&stage_b, b"candidate B").unwrap();
        fs::write(&lock, b"").unwrap();
        make_executable(&destination);
        make_executable(&stage_a);
        make_executable(&stage_b);
        let snapshot = present_snapshot(&destination, "0.1.8");

        let shims = directory.0.join("shims");
        fs::create_dir_all(&shims).unwrap();
        let entered_move = directory.0.join("entered-move");
        let continue_move = directory.0.join("continue-move");
        let mv_shim = format!(
            "#!/bin/sh\nif [ \"$2\" = {} ]; then : > {}; while [ ! -e {} ]; do sleep 0.01; done; fi\nexec /bin/mv \"$@\"\n",
            shell_quote(stage_a.to_str().unwrap()),
            shell_quote(entered_move.to_str().unwrap()),
            shell_quote(continue_move.to_str().unwrap())
        );
        let mv_path = shims.join("mv");
        fs::write(&mv_path, mv_shim).unwrap();
        let mut permissions = fs::metadata(&mv_path).unwrap().permissions();
        permissions.set_mode(0o755);
        fs::set_permissions(&mv_path, permissions).unwrap();
        let path = format!("{}:/usr/bin:/bin:/usr/sbin:/sbin", shims.display());

        let first = ProcessCommand::new("/bin/sh")
            .arg("-c")
            .arg(promotion_script(
                cli_bin.to_str().unwrap(),
                destination.to_str().unwrap(),
                stage_a.to_str().unwrap(),
                &snapshot,
            ))
            .env("PATH", &path)
            .process_group(0)
            .spawn()
            .unwrap();
        if !wait_for_test_file(&entered_move, Duration::from_secs(5)) {
            unsafe {
                libc::kill(-(first.id() as i32), libc::SIGKILL);
            }
            let stalled = first.wait_with_output().unwrap();
            panic!(
                "first promotion did not reach its guarded move: {}",
                String::from_utf8_lossy(&stalled.stderr)
            );
        }

        let second = ProcessCommand::new("/bin/sh")
            .arg("-c")
            .arg(promotion_script(
                cli_bin.to_str().unwrap(),
                destination.to_str().unwrap(),
                stage_b.to_str().unwrap(),
                &snapshot,
            ))
            .env("PATH", &path)
            .output()
            .unwrap();
        fs::write(&continue_move, b"continue").unwrap();
        let first = first.wait_with_output().unwrap();

        assert!(
            !second.status.success(),
            "competing promotion unexpectedly succeeded: {}",
            String::from_utf8_lossy(&second.stderr)
        );
        assert!(
            first.status.success(),
            "first promotion failed: {}",
            String::from_utf8_lossy(&first.stderr)
        );
        assert_eq!(fs::read(&destination).unwrap(), b"candidate A");
        assert!(
            stage_b.exists(),
            "refused retry must retain its staged input"
        );
        assert!(
            lock.is_file(),
            "the lock inode must persist between retries"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn interrupted_promotion_parent_keeps_retry_excluded_until_child_finishes() {
        use std::os::unix::process::ExitStatusExt;

        let directory = TestDirectory::new("satellite-promotion-interrupted-parent");
        let cli_bin = directory.0.join("bin");
        fs::create_dir_all(&cli_bin).unwrap();
        let destination = cli_bin.join("tightbeam");
        let stage_a = cli_bin.join(".tightbeam.update-first");
        let stage_b = cli_bin.join(".tightbeam.update-retry");
        let lock = cli_bin.join(".tightbeam-refresh.lock");
        fs::write(&destination, b"prior CLI").unwrap();
        fs::write(&stage_a, b"first candidate").unwrap();
        fs::write(&stage_b, b"retry candidate").unwrap();
        fs::write(&lock, b"").unwrap();
        make_executable(&destination);
        make_executable(&stage_a);
        make_executable(&stage_b);

        let original_snapshot = present_snapshot(&destination, "0.1.8");
        let first_snapshot = present_snapshot(&stage_a, "0.1.8");
        let shims = directory.0.join("shims");
        fs::create_dir_all(&shims).unwrap();
        let entered_move = directory.0.join("entered-move");
        let continue_move = directory.0.join("continue-move");
        let mv_shim = format!(
            "#!/bin/sh\nif [ \"$2\" = {} ]; then : > {}; while [ ! -e {} ]; do /bin/sleep 0.01; done; fi\n/bin/mv \"$@\"\n",
            shell_quote(stage_a.to_str().unwrap()),
            shell_quote(entered_move.to_str().unwrap()),
            shell_quote(continue_move.to_str().unwrap())
        );
        let mv_path = shims.join("mv");
        fs::write(&mv_path, mv_shim).unwrap();
        make_executable(&mv_path);
        let path = format!("{}:/usr/bin:/bin:/usr/sbin:/sbin", shims.display());

        let mut first = ProcessCommand::new("/bin/sh")
            .arg("-c")
            .arg(promotion_script(
                cli_bin.to_str().unwrap(),
                destination.to_str().unwrap(),
                stage_a.to_str().unwrap(),
                &original_snapshot,
            ))
            .env("PATH", &path)
            .process_group(0)
            .spawn()
            .unwrap();
        if !wait_for_test_file(&entered_move, Duration::from_secs(5)) {
            unsafe {
                libc::kill(-(first.id() as i32), libc::SIGKILL);
            }
            let _ = first.wait_with_output().unwrap();
            panic!("first promotion did not reach its guarded move");
        }

        let interrupted = unsafe { libc::kill(first.id() as i32, libc::SIGKILL) };
        let first_status = first.wait().unwrap();
        let blocked_retry = ProcessCommand::new("/bin/sh")
            .arg("-c")
            .arg(promotion_script(
                cli_bin.to_str().unwrap(),
                destination.to_str().unwrap(),
                stage_b.to_str().unwrap(),
                &original_snapshot,
            ))
            .env("PATH", &path)
            .output()
            .unwrap();

        // Let the already-checked child finish even when an assertion above
        // would fail; the test must not leave a background mutator behind.
        fs::write(&continue_move, b"continue").unwrap();

        let mut retry_completed = false;
        if !blocked_retry.status.success() {
            for _ in 0..500 {
                let retry = ProcessCommand::new("/bin/sh")
                    .arg("-c")
                    .arg(promotion_script(
                        cli_bin.to_str().unwrap(),
                        destination.to_str().unwrap(),
                        stage_b.to_str().unwrap(),
                        &first_snapshot,
                    ))
                    .env("PATH", &path)
                    .output()
                    .unwrap();
                if retry.status.success() {
                    retry_completed = true;
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
        }

        if !retry_completed {
            unsafe {
                libc::kill(-(first.id() as i32), libc::SIGKILL);
            }
        }
        assert_eq!(interrupted, 0, "could not interrupt promotion parent");
        assert_eq!(
            first_status.signal(),
            Some(libc::SIGKILL),
            "promotion parent did not terminate while its child was blocked"
        );
        assert!(
            !blocked_retry.status.success(),
            "retry acquired the lock while a surviving child could still promote: {}",
            String::from_utf8_lossy(&blocked_retry.stderr)
        );
        assert!(
            retry_completed,
            "retry did not succeed after the child finished"
        );
        assert_eq!(fs::read(&destination).unwrap(), b"retry candidate");
        assert!(
            !stage_b.exists(),
            "successful retry should consume its stage"
        );
        assert!(
            lock.is_file(),
            "the lock inode must persist between retries"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn an_empty_persistent_lock_file_allows_safe_retry_after_creation_interruption() {
        let directory = TestDirectory::new("satellite-promotion-retry");
        let cli_bin = directory.0.join("bin");
        fs::create_dir_all(&cli_bin).unwrap();
        let destination = cli_bin.join("tightbeam");
        let lock = cli_bin.join(".tightbeam-refresh.lock");
        let failed_stage = cli_bin.join(".tightbeam.update-failed");
        let retry_stage = cli_bin.join(".tightbeam.update-retry");
        fs::write(&destination, b"prior CLI").unwrap();
        fs::write(&lock, b"").unwrap();
        fs::write(&failed_stage, b"failed candidate").unwrap();
        make_executable(&destination);
        make_executable(&failed_stage);

        let snapshot = present_snapshot(&destination, "0.1.8");
        let changed_snapshot = RemoteCliSnapshot::Present {
            version: "0.1.8".to_owned(),
            sha256: promotion_test_sha256(&failed_stage),
            build: None,
        };
        let failed = ProcessCommand::new("/bin/sh")
            .arg("-c")
            .arg(promotion_script(
                cli_bin.to_str().unwrap(),
                destination.to_str().unwrap(),
                failed_stage.to_str().unwrap(),
                &changed_snapshot,
            ))
            .output()
            .unwrap();
        assert!(!failed.status.success());
        assert_eq!(fs::read(&destination).unwrap(), b"prior CLI");
        assert!(lock.is_file(), "empty lock inode should remain reusable");

        fs::write(&retry_stage, b"retry candidate").unwrap();
        make_executable(&retry_stage);
        let retry = ProcessCommand::new("/bin/sh")
            .arg("-c")
            .arg(promotion_script(
                cli_bin.to_str().unwrap(),
                destination.to_str().unwrap(),
                retry_stage.to_str().unwrap(),
                &snapshot,
            ))
            .output()
            .unwrap();
        assert!(
            retry.status.success(),
            "retry failed after partial lock creation: {}",
            String::from_utf8_lossy(&retry.stderr)
        );
        assert_eq!(fs::read(&destination).unwrap(), b"retry candidate");
        assert!(
            lock.is_file(),
            "successful use must not unlink the lock inode"
        );
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    #[test]
    fn assimilate_uses_the_verified_darwin_asset_and_reports_already_current() {
        let fixture = test_release_fixture(b"candidate-darwin-cli", "darwin", "arm64", None);
        let executable = fixture._directory.0.join("tightbeam/bin/tightbeam");
        let mut fetcher = FakeReleaseAssetFetcher {
            assets: fixture.assets.clone(),
            ..FakeReleaseAssetFetcher::default()
        };
        let mut io = FakeIo {
            executable: Some(executable),
            responses: vec![
                Ok(probe_response(
                    "Darwin arm64",
                    &["node", "npm", "rsync", "claude", "codex"],
                )),
                Ok(String::new()),
                Ok("/remote\n".to_owned()),
                Ok(String::new()),
                Ok("missing\n".to_owned()),
                Ok(String::new()),
                Ok(String::new()),
                Ok(String::new()),
                Ok(format!("{}  staged-cli\n", fixture.binary_sha256)),
                Ok(format!("{}\n", fixture.identity.version)),
                Ok(String::new()),
            ],
            ..FakeIo::default()
        };

        assimilate_with_asset_fetcher(&mut io, args(), &mut fetcher).unwrap();

        assert!(
            io.logs
                .iter()
                .any(|line| { line.contains(&fixture.package_name) && line.contains("selected") })
        );
        assert!(io.logs.iter().any(|line| {
            line.contains("CLI updated (missing ->") && line.contains(&fixture.package_name)
        }));
        assert!(io.commands.iter().any(|(file, args)| {
            file == "scp" && args.iter().any(|arg| arg.contains(".tightbeam.update-"))
        }));

        let mut already_current_fetcher = FakeReleaseAssetFetcher {
            assets: fixture.assets.clone(),
            ..FakeReleaseAssetFetcher::default()
        };
        let mut already_current_io = FakeIo {
            executable: Some(fixture._directory.0.join("tightbeam/bin/tightbeam")),
            responses: vec![
                Ok(probe_response(
                    "Darwin arm64",
                    &["node", "npm", "rsync", "claude", "codex"],
                )),
                Ok(String::new()),
                Ok("/remote\n".to_owned()),
                Ok(String::new()),
                Ok(format!(
                    "present\n{}\n{}  /remote/.tightbeam/bin/tightbeam\n",
                    fixture.identity.version, fixture.binary_sha256
                )),
            ],
            ..FakeIo::default()
        };

        assimilate_with_asset_fetcher(
            &mut already_current_io,
            args(),
            &mut already_current_fetcher,
        )
        .unwrap();
        assert!(
            already_current_io
                .logs
                .iter()
                .any(|line| line.contains("CLI already current"))
        );
        assert!(
            !already_current_io
                .commands
                .iter()
                .any(|(file, _)| file == "scp")
        );
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    struct ScratchSystemIo {
        executable: PathBuf,
        messages: Vec<String>,
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    impl CeremonyIo for ScratchSystemIo {
        fn log(&mut self, message: &str) {
            self.messages.push(message.to_owned());
            eprintln!("{message}");
        }

        fn warn(&mut self, message: &str) {
            self.messages.push(message.to_owned());
            eprintln!("WARNING: {message}");
        }

        fn exec(
            &mut self,
            file: &str,
            args: &[String],
            timeout: Duration,
        ) -> Result<String, ExecFailure> {
            SystemIo.exec(file, args, timeout)
        }

        fn dispatch(
            &mut self,
            _request: &RequestSpec,
        ) -> Result<Option<serde_json::Value>, String> {
            Err("scratch refresh test must not dispatch".to_owned())
        }

        fn current_exe(&self) -> Result<PathBuf, String> {
            Ok(self.executable.clone())
        }
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    fn serve_release_assets(
        assets: std::collections::HashMap<String, Vec<u8>>,
        requests: usize,
    ) -> (String, thread::JoinHandle<()>) {
        use std::io::BufRead;
        use std::net::TcpListener;

        let assets = assets
            .into_iter()
            .map(|(key, value)| {
                let (_, name) = key.split_once('/').unwrap();
                (name.to_owned(), value)
            })
            .collect::<std::collections::HashMap<_, _>>();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            for _ in 0..requests {
                let (mut stream, _) = listener.accept().unwrap();
                let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
                let mut request = String::new();
                reader.read_line(&mut request).unwrap();
                loop {
                    let mut header = String::new();
                    reader.read_line(&mut header).unwrap();
                    if header == "\r\n" || header == "\n" || header.is_empty() {
                        break;
                    }
                }
                let name = request
                    .split_whitespace()
                    .nth(1)
                    .and_then(|path| path.rsplit('/').next())
                    .unwrap_or_default();
                if let Some(bytes) = assets.get(name) {
                    write!(
                        stream,
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        bytes.len()
                    )
                    .unwrap();
                    stream.write_all(bytes).unwrap();
                } else {
                    stream
                        .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        .unwrap();
                }
                stream.flush().unwrap();
            }
        });
        (
            format!("http://{address}/repos/clickety-clacks/tightbeam"),
            server,
        )
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    #[test]
    #[ignore = "requires the authorized Linux sender-to-macOS scratch route"]
    fn linux_sender_to_macos_scratch_selects_stages_and_retries_the_exact_darwin_candidate() {
        use std::os::unix::fs::PermissionsExt;

        let ssh_dest = std::env::var("TB_SATELLITE_REFRESH_SSH_DEST")
            .expect("set the authorized macOS scratch destination for this Linux sender test");
        let candidate_binary = std::env::var_os("TB_SATELLITE_REFRESH_CANDIDATE_BINARY")
            .map(PathBuf::from)
            .expect("set the exact candidate Darwin executable staged on the macOS scratch host");
        let binary_bytes = fs::read(&candidate_binary).expect("read candidate Darwin CLI");
        let git = ProcessCommand::new("git")
            .args(["rev-parse", "HEAD"])
            .current_dir(env!("CARGO_MANIFEST_DIR"))
            .output()
            .unwrap();
        assert!(git.status.success());
        let commit = String::from_utf8(git.stdout).unwrap().trim().to_owned();
        assert_eq!(commit.len(), 40);

        let fixture = test_release_fixture(&binary_bytes, "darwin", "arm64", Some(&commit));
        let executable = fixture._directory.0.join("tightbeam/bin/tightbeam");
        let mut io = ScratchSystemIo {
            executable,
            messages: Vec::new(),
        };
        let home = ssh(&mut io, false, &ssh_dest, "printf '%s\\n' \"$HOME\"")
            .unwrap()
            .trim()
            .to_owned();
        assert!(
            home.starts_with("/Users/"),
            "unexpected macOS scratch home path: {home}"
        );
        let root = format!(
            "{home}/tmp/tightbeam-satellite-refresh-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        );
        assert!(root.starts_with(&format!("{home}/tmp/tightbeam-satellite-refresh-")));
        let cli_bin = format!("{root}/bin");
        let destination = format!("{cli_bin}/tightbeam");

        let target = ssh(&mut io, false, &ssh_dest, "uname -sm").unwrap();
        assert_eq!(
            target_from_probe(&target).as_deref(),
            Some(DARWIN_AARCH64_TARGET)
        );
        ssh(
            &mut io,
            false,
            &ssh_dest,
            &format!("mkdir -p {}", remote_path(&cli_bin)),
        )
        .unwrap();

        let old_directory = TestDirectory::new("old-satellite-cli");
        let old_cli = old_directory.0.join("tightbeam");
        fs::write(
            &old_cli,
            "#!/bin/sh\n[ \"$1\" = version ] || exit 2\nprintf '0.1.8\\n'\n",
        )
        .unwrap();
        fs::set_permissions(&old_cli, fs::Permissions::from_mode(0o755)).unwrap();
        io.exec(
            "scp",
            &[
                "-o".to_owned(),
                "BatchMode=yes".to_owned(),
                "--".to_owned(),
                old_cli.display().to_string(),
                format!("{ssh_dest}:{destination}"),
            ],
            REMOTE_COMMAND_TIMEOUT,
        )
        .unwrap();
        ssh(
            &mut io,
            false,
            &ssh_dest,
            &format!("chmod +x {}", remote_path(&destination)),
        )
        .unwrap();
        let original = remote_cli_snapshot(&mut io, &ssh_dest, &destination).unwrap();
        assert!(matches!(
            &original,
            RemoteCliSnapshot::Present { version, .. } if version == "0.1.8"
        ));

        let release_url = serve_release_assets(fixture.assets.clone(), 6);
        ssh(
            &mut io,
            false,
            &ssh_dest,
            &format!("chmod 0555 {}", remote_path(&cli_bin)),
        )
        .unwrap();
        let mut first_fetcher = HttpReleaseAssetFetcher::at(release_url.0.clone());
        let first = refresh_darwin_cli(&mut io, &mut first_fetcher, false, &ssh_dest, &cli_bin);
        let first_error = first.expect_err("read-only scratch directory must reject staging");
        eprintln!(
            "expected scratch transfer failure: {}",
            command_failure(&first_error)
        );
        let after_failure = remote_cli_snapshot(&mut io, &ssh_dest, &destination).unwrap();
        assert_eq!(
            after_failure, original,
            "failed transfer must preserve the old CLI"
        );

        ssh(
            &mut io,
            false,
            &ssh_dest,
            &format!("chmod 0755 {}", remote_path(&cli_bin)),
        )
        .unwrap();
        let mut retry_fetcher = HttpReleaseAssetFetcher::at(release_url.0);
        refresh_darwin_cli(&mut io, &mut retry_fetcher, false, &ssh_dest, &cli_bin).unwrap();
        release_url.1.join().unwrap();

        let after_retry = remote_cli_snapshot(&mut io, &ssh_dest, &destination).unwrap();
        assert_eq!(
            after_retry,
            RemoteCliSnapshot::Present {
                version: env!("CARGO_PKG_VERSION").to_owned(),
                sha256: fixture.binary_sha256.clone(),
                build: None,
            }
        );
        eprintln!(
            "scratch transfer verified: source={commit}; Linux sender selected {}; target={}; prior={} preserved after failed scp; retry ran native candidate version {} with sha256 {}; remote={}",
            fixture.package_name,
            target.trim(),
            match original {
                RemoteCliSnapshot::Present { version, .. } => version,
                RemoteCliSnapshot::Missing => "missing".to_owned(),
            },
            env!("CARGO_PKG_VERSION"),
            fixture.binary_sha256,
            destination
        );
    }

    fn local_platform() -> &'static str {
        match local_target_triple() {
            "aarch64-apple-darwin" => "Darwin arm64",
            "x86_64-apple-darwin" => "Darwin x86_64",
            "aarch64-unknown-linux-gnu" => "Linux aarch64",
            _ => "Linux x86_64",
        }
    }

    /// What a satisfied host answers the probe with. Named binaries are found; every
    /// other requirement of the run is reported MISSING, so a test that wants a green
    /// probe has to say which prerequisites it is claiming.
    fn probe_response(platform: &str, found: &[&str]) -> String {
        let mut lines = vec![platform.to_owned()];
        for binary in found {
            lines.push(format!("{binary} /usr/bin/{binary}"));
        }
        lines.push("base-dir ABSENT".to_owned());
        lines.join("\n") + "\n"
    }

    fn healthy_probe() -> String {
        probe_response(
            local_platform(),
            &["node", "npm", "rsync", "claude", "codex"],
        )
    }

    fn exec_failure(stderr: &str) -> ExecFailure {
        ExecFailure {
            message: "process exited with status 1".to_owned(),
            stdout: String::new(),
            stderr: stderr.to_owned(),
            status: Some(1),
            timed_out: false,
        }
    }

    fn unreachable(stderr: &str) -> ExecFailure {
        ExecFailure {
            status: Some(255),
            ..exec_failure(stderr)
        }
    }

    #[test]
    fn update_clients_asks_every_satellite_and_reports_each_outcome() {
        let current = env!("CARGO_PKG_VERSION");
        let mut io = FakeIo {
            responses: vec![
                Ok(format!("{current}\n")),
                Ok("0.0.9\n".to_owned()),
                Ok(format!("{}\n", local_platform())),
                Ok(String::new()),
                Ok(String::new()),
                Ok(String::new()),
                Ok(format!("{current}\n")),
                Ok(String::new()),
                Err(unreachable("connection refused")),
                Err(exec_failure("permission denied")),
            ],
            dispatch_responses: vec![Ok(Some(serde_json::json!({
                "hosts": [
                    {"name": "a-current", "ssh": "a", "cliBin": "/srv/a/bin"},
                    {"name": "b-old", "ssh": "b", "cliBin": "/srv/b/bin"},
                    {"name": "c-down", "ssh": "c", "cliBin": "/srv/c/bin"},
                    {"name": "d-refused", "ssh": "d", "cliBin": "/srv/d/bin"},
                    {"name": "e-unregistered-path", "ssh": "e", "cliBin": null}
                ]
            })))],
            ..FakeIo::default()
        };

        let error = update_clients_with(&mut io, &Identity::User("carla".to_owned())).unwrap_err();

        assert_eq!(
            io.dispatched,
            vec![r#"{"asUser":"carla","verb":"update-clients","params":{}}"#]
        );
        assert_eq!(io.commands[0].0, "ssh");
        assert_eq!(
            io.commands[0].1.last().unwrap(),
            "'/srv/a/bin/tightbeam' version"
        );
        assert_eq!(
            io.commands
                .iter()
                .map(|(file, _args)| file.as_str())
                .collect::<Vec<_>>(),
            vec![
                "ssh", "ssh", "ssh", "ssh", "scp", "ssh", "ssh", "ssh", "ssh", "ssh"
            ]
        );
        let transcript = io.logs.join("\n");
        assert!(transcript.contains(&format!(
            "[update-clients] a-current: already current ({current})"
        )));
        assert!(transcript.contains(&format!(
            "[update-clients] b-old: updated (0.0.9 -> {current})"
        )));
        assert!(transcript.contains("[update-clients] c-down: unreachable — connection refused"));
        assert!(
            transcript.contains("[update-clients] d-refused: question failed — permission denied")
        );
        assert!(
            transcript
                .contains("[update-clients] e-unregistered-path: refused — no CLI path registered")
        );
        assert_eq!(
            error,
            "update-clients failed for 3 host(s); see per-host outcomes above"
        );
    }

    fn one_update_host(responses: Vec<Result<String, ExecFailure>>) -> FakeIo {
        FakeIo {
            responses,
            dispatch_responses: vec![Ok(Some(serde_json::json!({
                "hosts": [
                    {"name": "satellite", "ssh": "satellite.local", "cliBin": "/srv/tightbeam/bin"}
                ]
            })))],
            ..FakeIo::default()
        }
    }

    #[test]
    fn update_clients_preserves_option_like_destinations_and_spaced_cli_paths() {
        let current = env!("CARGO_PKG_VERSION");
        let mut io = FakeIo {
            responses: vec![
                Ok("0.0.9\n".to_owned()),
                Ok(format!("{}\n", local_platform())),
                Ok(String::new()),
                Ok(String::new()),
                Ok(String::new()),
                Ok(format!("{current}\n")),
                Ok(String::new()),
            ],
            dispatch_responses: vec![Ok(Some(serde_json::json!({
                "hosts": [
                    {"name": "mistyped", "ssh": "-mistyped-host", "cliBin": "/srv/tight beam/bin"}
                ]
            })))],
            ..FakeIo::default()
        };

        update_clients_with(&mut io, &Identity::User("carla".to_owned())).unwrap();

        assert_eq!(
            io.commands[0].1,
            [
                "-o",
                "BatchMode=yes",
                "--",
                "-mistyped-host",
                "'/srv/tight beam/bin/tightbeam' version",
            ]
        );
        assert_eq!(io.commands[3].0, "scp");
        assert_eq!(io.commands[3].1[2], "--");
        assert_eq!(io.commands[3].1[3], "/tmp/tightbeam");
        // The destination is LITERAL, quotes and all absent. This assertion used to require
        // the shell-quoted form and so pinned a real bug in place: under SFTP -- scp's
        // default since OpenSSH 9.0 -- the quotes become part of the filename and assimilate
        // cannot install the CLI on any modern host. The space in "tight beam" is still the
        // point of the fixture: it must survive UNQUOTED, because SFTP never word-splits.
        assert_eq!(
            io.commands[3].1[4]
                .split(".tightbeam.update-")
                .next()
                .unwrap(),
            "-mistyped-host:/srv/tight beam/bin/"
        );
        assert!(
            !io.commands[3].1[4].contains('\''),
            "an SFTP destination must not be shell-quoted: {}",
            io.commands[3].1[4]
        );
    }

    #[test]
    fn chatty_version_answer_is_refused_as_ambiguous() {
        let current = env!("CARGO_PKG_VERSION");
        let mut io = one_update_host(vec![Ok(format!(
            "Welcome to satellite.local\nmaintenance tonight\n{current}\n"
        ))]);

        let error = update_clients_with(&mut io, &Identity::User("carla".to_owned())).unwrap_err();

        assert_eq!(
            io.commands
                .iter()
                .map(|(file, _)| file.as_str())
                .collect::<Vec<_>>(),
            vec!["ssh"]
        );
        assert!(io.logs[0].contains("question failed"));
        assert!(error.contains("failed for 1 host"));
    }

    #[test]
    fn malformed_or_multiple_version_answers_are_refused() {
        for answer in [
            "0.1.0-warning localized text\n",
            "0.1.0\n0.1.0\n",
            "9.9.9\n0.1.0-warning localized text\n",
        ] {
            let mut io = one_update_host(vec![Ok(answer.to_owned())]);

            let error =
                update_clients_with(&mut io, &Identity::User("carla".to_owned())).unwrap_err();

            assert_eq!(io.commands.len(), 1, "answer {answer:?} must not ship");
            assert!(io.logs[0].contains("question failed"));
            assert!(error.contains("failed for 1 host"));
        }
    }

    #[test]
    fn failed_version_question_does_not_ship() {
        let mut io = one_update_host(vec![Err(exec_failure("tightbeam: version refused"))]);

        let error = update_clients_with(&mut io, &Identity::User("carla".to_owned())).unwrap_err();

        assert_eq!(
            io.commands
                .iter()
                .map(|(file, _)| file.as_str())
                .collect::<Vec<_>>(),
            vec!["ssh"]
        );
        assert!(io.logs[0].contains("question failed"));
        assert!(error.contains("failed for 1 host"));
    }

    #[test]
    fn incompatible_target_does_not_ship() {
        let remote = if local_target_triple().contains("apple") {
            "Linux x86_64"
        } else {
            "Darwin arm64"
        };
        let mut io = one_update_host(vec![Ok("0.0.9\n".to_owned()), Ok(format!("{remote}\n"))]);

        let error = update_clients_with(&mut io, &Identity::User("carla".to_owned())).unwrap_err();

        assert_eq!(
            io.commands
                .iter()
                .map(|(file, _)| file.as_str())
                .collect::<Vec<_>>(),
            vec!["ssh", "ssh"]
        );
        assert!(io.logs[0].contains("incompatible"));
        assert!(error.contains("failed for 1 host"));
    }

    #[test]
    fn a_staged_binary_that_cannot_execute_is_removed_without_promotion() {
        let current = env!("CARGO_PKG_VERSION");
        let mut io = one_update_host(vec![
            Ok("0.0.9\n".to_owned()),
            Ok(format!("{}\n", local_platform())),
            Ok(String::new()),
            Ok(String::new()),
            Ok(String::new()),
            Err(exec_failure("cannot execute binary file")),
            Ok(String::new()),
        ]);

        let error = update_clients_with(&mut io, &Identity::User("carla".to_owned())).unwrap_err();
        let remote_scripts = io
            .commands
            .iter()
            .filter(|(file, _)| file == "ssh")
            .filter_map(|(_, args)| args.last())
            .cloned()
            .collect::<Vec<_>>();

        assert!(remote_scripts.iter().any(|script| {
            script.contains(".tightbeam.update-") && script.ends_with(" version")
        }));
        assert!(
            remote_scripts
                .last()
                .is_some_and(|script| script.starts_with("rm -f "))
        );
        assert!(
            !remote_scripts
                .iter()
                .any(|script| script.starts_with("mv -f "))
        );
        assert!(io.logs[0].contains("cannot execute binary file"));
        assert!(error.contains("failed for 1 host"));
        assert!(
            !io.logs
                .join("\n")
                .contains(&format!("updated (0.0.9 -> {current})"))
        );
    }

    #[test]
    fn an_interrupted_copy_attempts_to_remove_its_partial_stage() {
        let mut io = FakeIo {
            responses: vec![
                Ok(String::new()),
                Err(exec_failure("copy interrupted")),
                Ok(String::new()),
            ],
            ..FakeIo::default()
        };

        let error = ship_current_cli(&mut io, false, "satellite.local", "/srv/bin").unwrap_err();

        assert_eq!(command_failure(&error), "copy interrupted");
        assert_eq!(io.commands.last().unwrap().0, "ssh");
        assert!(
            io.commands
                .last()
                .unwrap()
                .1
                .last()
                .unwrap()
                .starts_with("rm -f ")
        );
    }

    #[test]
    fn a_timed_out_command_kills_a_descendant_that_holds_its_pipes() {
        let mut io = SystemIo;
        let started = Instant::now();

        let error = io
            .exec(
                "/bin/sh",
                &["-c".to_owned(), "sleep 5 & wait".to_owned()],
                Duration::from_millis(500),
            )
            .unwrap_err();

        assert!(error.timed_out);
        assert!(error.message.contains("timed out"));
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    /// The inherited disposition has to be installed in the process that execs this test
    /// binary. Changing it in the cargo test process would auto-reap children belonging to
    /// unrelated tests running in parallel. The outer run therefore re-execs exactly this
    /// test with SIGCHLD ignored; the inner run exercises `SystemIo` in that inherited
    /// environment.
    ///
    /// The command's leader exits after forking a pipe-holding descendant. A correct
    /// executor keeps that leader as a zombie, remains armed until the deadline, and then
    /// kills the still-identified group. On linux without the parent-side reset, the
    /// kernel auto-reaps the leader, `waitid` returns ECHILD, and the executor reports a
    /// non-timeout failure after signalling a group id whose leader it no longer owns.
    #[test]
    fn an_inherited_sigchld_ignore_keeps_timeout_group_identity_reserved() {
        const INNER: &str = "TIGHTBEAM_SIGCHLD_CEREMONY_INNER";
        const DIR: &str = "TIGHTBEAM_SIGCHLD_CEREMONY_DIR";

        if std::env::var_os(INNER).is_some() {
            let dir = PathBuf::from(std::env::var_os(DIR).expect("outer test supplied temp dir"));
            let forked = dir.join("descendant-forked");
            let survived = dir.join("descendant-survived");
            let script = format!(
                "(sleep 2; echo survived > '{}') & echo forked > '{}'; exit 0",
                survived.display(),
                forked.display()
            );
            let mut io = SystemIo;
            let error = io
                .exec(
                    "/bin/sh",
                    &["-c".to_owned(), script],
                    Duration::from_millis(500),
                )
                .unwrap_err();
            let disposition_after_exec = unsafe { libc::signal(libc::SIGCHLD, libc::SIG_DFL) };

            assert!(forked.exists(), "the pipe-holding descendant never started");
            assert_eq!(
                disposition_after_exec,
                libc::SIG_DFL,
                "the executor left its inherited SIGCHLD ignore in force"
            );
            assert!(error.timed_out, "wrong failure band: {}", error.message);
            assert!(error.message.contains("timed out"));
            return;
        }

        let dir =
            std::env::temp_dir().join(format!("tightbeam-ceremony-sigchld-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();

        let mut command = ProcessCommand::new(std::env::current_exe().unwrap());
        command
            .args([
                "--exact",
                "ceremonies::tests::an_inherited_sigchld_ignore_keeps_timeout_group_identity_reserved",
                "--nocapture",
            ])
            .env(INNER, "1")
            .env(DIR, &dir)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        unsafe {
            command.pre_exec(|| {
                if libc::signal(libc::SIGCHLD, libc::SIG_IGN) == libc::SIG_ERR {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }

        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "inherited-SIGCHLD child failed:\nstdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );

        thread::sleep(Duration::from_millis(2_100));
        assert!(
            !dir.join("descendant-survived").exists(),
            "the timed-out command left its pipe-holding descendant alive"
        );
        fs::remove_dir_all(dir).unwrap();
    }

    fn args() -> AssimilateArgs {
        AssimilateArgs {
            ssh_dest: "carla@work-1.local".to_owned(),
            identity: Identity::User("carla".to_owned()),
            name: None,
            base_dir: "~/.tightbeam".to_owned(),
            harnesses: vec!["claude".to_owned(), "codex".to_owned()],
            catalog: crate::harnesses::catalog().unwrap(),
            dry_run: false,
        }
    }

    #[test]
    fn validates_harnesses() {
        let catalog = crate::harnesses::catalog().unwrap();
        assert_eq!(
            validate_harnesses(&["fixture".to_owned()], &catalog),
            Ok(())
        );
        assert_eq!(
            validate_harnesses(&["other".to_owned()], &catalog),
            Err("unsupported harness: other".to_owned())
        );
    }

    #[test]
    fn fixture_only_projection_drives_assimilation_provisioning() {
        let mut io = FakeIo {
            responses: vec![Ok(probe_response(
                local_platform(),
                &["node", "npm", "rsync", "fixture"],
            ))],
            ..FakeIo::default()
        };
        let mut fixture_args = args();
        fixture_args.dry_run = true;
        fixture_args.harnesses = vec!["fixture".to_owned()];
        fixture_args.catalog = HarnessCatalog {
            harnesses: vec![crate::harnesses::HarnessProjection {
                satellite: true,
                providers: None,
                wire_name: "fixture".to_owned(),
                install_package: "fixture-package".to_owned(),
                cli_binary: "fixture".to_owned(),
                process_markers: vec!["fixture-acp".to_owned()],
            }],
        };

        assimilate_with(&mut io, fixture_args).unwrap();
        let transcript = io.logs.join("\n");
        assert!(transcript.contains("fixture-package"));
        assert!(!transcript.contains("claude-package"));
        assert!(!transcript.contains("codex-package"));
    }

    #[test]
    fn empty_tilde_suffix_is_shell_quoted_like_typescript() {
        assert_eq!(remote_path("~/"), "~/''");
        assert_eq!(remote_path("~/.tightbeam"), "~/.tightbeam");
    }

    #[test]
    fn local_target_is_supported_by_assimilation() {
        assert!(matches!(
            local_target_triple(),
            "aarch64-apple-darwin"
                | "x86_64-apple-darwin"
                | "aarch64-unknown-linux-gnu"
                | "x86_64-unknown-linux-gnu"
        ));
    }

    #[test]
    fn assimilate_runs_ts_step_order_and_ships_current_binary() {
        let mut io = FakeIo {
            responses: vec![
                Ok(healthy_probe()),
                Ok(String::new()),
                Ok("/Users/remote/.tightbeam\n".to_owned()),
                Ok("harvested\n".to_owned()),
                Ok("present\n".to_owned()),
                Ok(String::new()),
                Ok(String::new()),
                Ok(format!("{}\n", env!("CARGO_PKG_VERSION"))),
                Ok(String::new()),
            ],
            ..FakeIo::default()
        };
        assimilate_with(&mut io, args()).unwrap();
        assert_eq!(
            io.commands
                .iter()
                .map(|(file, _)| file.as_str())
                .collect::<Vec<_>>(),
            vec![
                "ssh", "ssh", "ssh", "ssh", "ssh", "scp", "ssh", "ssh", "ssh"
            ]
        );
        let probe = io.commands[0].1.last().unwrap();
        assert_eq!(
            io.commands[0].1[..4],
            ["-o", "BatchMode=yes", "--", "carla@work-1.local"]
        );
        for expected in [
            "uname -sm",
            "'node'",
            "'npm'",
            "'rsync'",
            "'claude'",
            "'codex'",
        ] {
            assert!(probe.contains(expected), "probe must observe {expected}");
        }
        // Literal, not shell-quoted — see the SFTP note at the scp call site.
        assert!(
            io.commands[5]
                .1
                .last()
                .unwrap()
                .contains(":/Users/remote/.tightbeam/bin/.tightbeam.update-")
        );
        let chmod = io.commands[6].1.last().unwrap();
        assert!(chmod.starts_with("chmod +x "));
        let verify = io.commands[7].1.last().unwrap();
        assert!(verify.ends_with(" version"));
        let install = io.commands[8].1.last().unwrap();
        assert!(install.starts_with("mv -f "));
        assert!(install.ends_with("'/Users/remote/.tightbeam/bin/tightbeam'"));
        let adapter_install = io.commands[3].1.last().unwrap();
        assert!(adapter_install.contains("claude-package"));
        assert!(adapter_install.contains("codex-package"));
        assert!(!adapter_install.contains("fixture-package"));
        assert!(!adapter_install.contains("absent-package"));
        assert_eq!(
            io.dispatched,
            vec![
                r#"{"asUser":"carla","verb":"register-host","params":{"name":"work-1.local","ssh":"carla@work-1.local","baseDir":"/Users/remote/.tightbeam","cliBin":"/Users/remote/.tightbeam/bin","adapterBinDir":"/Users/remote/.tightbeam/adapters/node_modules/.bin"}}"#
            ]
        );
        assert!(io.logs.contains(&"[assimilate] PROBE... ok".to_owned()));
        assert!(io.logs.contains(&"[assimilate] CLI... ok".to_owned()));
    }

    #[test]
    fn dry_run_prints_commands_and_skips_register() {
        let mut io = FakeIo {
            responses: vec![Ok(healthy_probe())],
            ..FakeIo::default()
        };
        let mut dry_args = args();
        dry_args.dry_run = true;
        assimilate_with(&mut io, dry_args).unwrap();
        assert_eq!(
            io.logs
                .iter()
                .filter(|line| line.starts_with("DRY "))
                .count(),
            7
        );
        assert!(
            io.logs
                .contains(&"[assimilate] REGISTER... skipped (--dry-run)".to_owned())
        );
        assert!(io.dispatched.is_empty());
    }

    /// #73: the probe is the one step a dry run performs rather than prints, and it
    /// is the only command it runs at all. Everything that writes stays a DRY line.
    #[test]
    fn dry_run_executes_the_probe_and_nothing_else() {
        let mut io = FakeIo {
            responses: vec![Ok(healthy_probe())],
            ..FakeIo::default()
        };
        let mut dry_args = args();
        dry_args.dry_run = true;
        assimilate_with(&mut io, dry_args).unwrap();

        assert_eq!(io.commands.len(), 1, "a dry run executes only the probe");
        assert_eq!(io.commands[0].0, "ssh");
        assert!(
            !io.logs
                .iter()
                .any(|line| line.starts_with("DRY ") && line.contains("uname")),
            "the probe must run, not be printed as a plan"
        );
        for written in ["mkdir", "npm install", "chmod"] {
            assert!(
                io.logs
                    .iter()
                    .any(|line| line.starts_with("DRY ") && line.contains(written)),
                "{written} must stay dry"
            );
        }
        assert!(
            io.logs
                .iter()
                .any(|line| line.contains("node: /usr/bin/node")),
            "a dry run reports what it observed"
        );
    }

    /// The fail-before/pass-after for #73 + #76 together: a host missing a harness CLI
    /// is rejected BY THE DRY RUN. Before the fix a dry run could not fail at all, and
    /// the probe never looked for a harness CLI in either mode -- which is how a
    /// satellite assimilated cleanly and then died on `claude: command not found`.
    #[test]
    fn dry_run_fails_on_a_host_missing_a_harness_cli() {
        let mut io = FakeIo {
            responses: vec![Ok(probe_response(
                local_platform(),
                &["node", "npm", "rsync", "codex"],
            ))],
            ..FakeIo::default()
        };
        let mut dry_args = args();
        dry_args.dry_run = true;

        let reason = assimilate_with(&mut io, dry_args).unwrap_err();

        assert!(reason.contains("claude"), "{reason}");
        assert!(reason.contains("carla@work-1.local"), "{reason}");
        assert!(reason.contains("never the vendors' software"), "{reason}");
        assert!(
            io.logs
                .iter()
                .any(|line| line.starts_with("[assimilate] PROBE... FAILED")),
            "the probe step itself must fail"
        );
        assert!(
            !io.logs
                .iter()
                .any(|line| line.starts_with("DRY ") && line.contains("npm install")),
            "a rejected host must not proceed to the install plan"
        );
    }

    /// npm was never probed though the next step runs `npm install` (#76).
    #[test]
    fn a_host_without_npm_is_rejected_before_the_adapter_install() {
        let mut io = FakeIo {
            responses: vec![Ok(probe_response(
                local_platform(),
                &["node", "rsync", "claude", "codex"],
            ))],
            ..FakeIo::default()
        };

        let reason = assimilate_with(&mut io, args()).unwrap_err();

        assert!(reason.contains("\n  npm "), "{reason}");
        assert!(reason.contains("missing 1 prerequisite"), "{reason}");
        assert_eq!(io.commands.len(), 1, "nothing runs after a failed probe");
    }

    #[test]
    fn dry_run_installs_only_selected_harness_adapters() {
        let catalog = HarnessCatalog {
            harnesses: [
                ("claude", "@agentclientprotocol/claude-agent-acp"),
                ("codex", "codex-acp"),
            ]
            .into_iter()
            .map(
                |(name, install_package)| crate::harnesses::HarnessProjection {
                    satellite: true,
                    providers: None,
                    wire_name: name.to_owned(),
                    install_package: install_package.to_owned(),
                    cli_binary: name.to_owned(),
                    process_markers: Vec::new(),
                },
            )
            .collect(),
        };

        let mut codex_io = FakeIo {
            responses: vec![Ok(healthy_probe())],
            ..FakeIo::default()
        };
        let mut codex_args = args();
        codex_args.dry_run = true;
        codex_args.harnesses = vec!["codex".to_owned()];
        codex_args.catalog = catalog.clone();
        assimilate_with(&mut codex_io, codex_args).unwrap();
        let codex_plan = codex_io.logs.join("\n");
        assert!(codex_plan.contains("codex-acp"));
        assert!(!codex_plan.contains("claude-agent-acp"));

        let mut all_io = FakeIo {
            responses: vec![Ok(healthy_probe())],
            ..FakeIo::default()
        };
        let mut all_args = args();
        all_args.dry_run = true;
        all_args.harnesses = catalog.names();
        all_args.catalog = catalog;
        assimilate_with(&mut all_io, all_args).unwrap();
        let all_plan = all_io.logs.join("\n");
        assert!(all_plan.contains("codex-acp"));
        assert!(all_plan.contains("claude-agent-acp"));
    }

    #[test]
    fn unsupported_darwin_is_reported_and_other_mismatches_keep_the_existing_skip() {
        let local_is_darwin = local_target_triple().contains("apple");
        let remote = if local_is_darwin {
            "Linux x86_64"
        } else {
            "Darwin x86_64"
        };
        let mut io = FakeIo {
            responses: vec![
                Ok(probe_response(
                    remote,
                    &["node", "npm", "rsync", "claude", "codex"],
                )),
                Ok(String::new()),
                Ok("/remote\n".to_owned()),
                Ok("present\n".to_owned()),
                Ok("present\n".to_owned()),
                Ok(String::new()),
            ],
            ..FakeIo::default()
        };
        if local_is_darwin {
            assimilate_with(&mut io, args()).unwrap();
            assert!(!io.logs.iter().any(|line| line == "[assimilate] CLI... ok"));
            assert!(io.warnings.iter().any(|line| {
                line.contains("build for")
                    && line.contains("re-run")
                    && line.contains("skipping CLI")
            }));
        } else {
            let error = assimilate_with(&mut io, args()).unwrap_err();
            assert!(error.contains("unsupported satellite target x86_64-apple-darwin"));
            assert!(io.logs.iter().any(|line| {
                line.contains("CLI... FAILED") && line.contains("only darwin-aarch64")
            }));
            assert!(io.warnings.is_empty());
        }
    }

    #[test]
    fn probe_failures_name_missing_runtime_and_batch_auth() {
        // A prerequisite verdict arrives already worded, and is passed through rather
        // than re-guessed. It used to be inferred from how many lines the probe had
        // printed, which is why it could name only node or rsync and never npm.
        let verdict = ExecFailure {
            message: "npm is missing on satellite work-1.local".to_owned(),
            stdout: String::new(),
            stderr: String::new(),
            status: None,
            timed_out: false,
        };
        assert_eq!(
            probe_failure(&verdict),
            "npm is missing on satellite work-1.local"
        );
        let auth = ExecFailure {
            message: "probe failed".to_owned(),
            stdout: String::new(),
            stderr: "Permission denied (publickey).".to_owned(),
            status: Some(255),
            timed_out: false,
        };
        assert_eq!(
            probe_failure(&auth),
            "ssh authentication failed; set up ssh keys for non-interactive access"
        );
    }

    /// The width deliberately fits the current 109-character token, but is not a capture
    /// gate. Capture owns provider shape; the pty owns presentation.

    #[test]
    fn staging_path_reads_the_wire_shape_the_gateway_actually_sends() {
        // Verbatim from a live gateway (2026-07-27), captured off the wire
        // during the production-install smoke. Every response key is lower-camelCase
        // because router.ex camelizes atom keys on the way out.
        let ready: serde_json::Value = serde_json::from_str(
            r#"{"provider":"anthropic","stagingPath":"/tmp/tightbeam-anthropic-onboard-7","leaseId":"lease-7","status":"ready"}"#,
        )
        .unwrap();

        assert_eq!(
            staging_path(&ready).unwrap(),
            "/tmp/tightbeam-anthropic-onboard-7"
        );
        assert_eq!(lease_id(&ready).unwrap(), "lease-7");
    }

    #[test]
    fn staging_path_rejects_the_snake_case_key_that_never_shipped() {
        // The bug this pins: reading "staging_path" matched nothing, so onboard failed
        // identically on every machine. A snake_case body must NOT satisfy the read --
        // otherwise a future "be liberal in what you accept" edit would hide a real
        // wire-contract break instead of surfacing it.
        let wrong: serde_json::Value =
            serde_json::from_str(r#"{"staging_path":"/tmp/x","status":"ready"}"#).unwrap();

        assert!(staging_path(&wrong).is_err());
    }

    #[test]
    fn default_name_strips_user_prefix() {
        assert_eq!(default_assimilate_name("worker.local"), "worker.local");
        assert_eq!(
            default_assimilate_name("carla@worker.local"),
            "worker.local"
        );
    }

    /// The gateway substitutes its own hostname for an unnamed machine, so an unnamed
    /// machine is safe in exactly one place. Everywhere else must refuse rather than
    /// guess -- a derived name that is not the registered one comes back `unknown_host`.
    #[test]
    fn an_unnamed_machine_is_allowed_only_where_the_gateway_default_is_correct() {
        assert_eq!(
            onboard_machine(Some("work-1".to_owned()), dispatch::Provisioned::Absent),
            Ok(Some("work-1".to_owned())),
            "the environment wins outright, including for agent shells"
        );
        assert_eq!(
            onboard_machine(None, dispatch::Provisioned::GatewayHost),
            Ok(None),
            "on the gateway host its own hostname IS this machine"
        );
        assert_eq!(
            onboard_machine(
                None,
                dispatch::Provisioned::Satellite {
                    machine: Some("work-1".to_owned())
                }
            ),
            Ok(Some("work-1".to_owned())),
            "a provisioned satellite needs no operator env"
        );

        for invalid in [
            dispatch::Provisioned::Satellite { machine: None },
            dispatch::Provisioned::Absent,
        ] {
            let reason = onboard_machine(None, invalid).unwrap_err();
            assert!(reason.contains("TIGHTBEAM_MACHINE"), "{reason}");
            assert!(reason.contains("REGISTERED"), "{reason}");
            assert!(reason.contains("onboard ITSELF"), "{reason}");
        }

        let stale =
            onboard_machine(None, dispatch::Provisioned::Satellite { machine: None }).unwrap_err();
        assert!(stale.contains("gateway.json has a URL"), "{stale}");
        assert!(!stale.contains("there is no gateway.json"), "{stale}");
    }

    /// Both legs failed on a missing harness CLI and neither said so: openai surfaced a
    /// bare `No such file or directory (os error 2)`, and anthropic reported that the
    /// setup-token "was not captured" -- blaming token parsing for a `command not found`.
    /// Now each names the binary, this host, the PATH it searched, and the repair.
    #[test]
    fn both_onboarding_legs_refuse_by_name_when_the_harness_cli_is_absent() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam-absent-harness-cli-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let empty = root.display().to_string();

        for (binary, harness) in [("codex", "codex"), ("claude", "claude")] {
            let reason = require_on_path(
                binary,
                &empty,
                &preflight::missing_harness_cli(binary, harness, "worker1", &empty),
            )
            .unwrap_err();
            assert!(reason.contains(binary), "{reason}");
            assert!(reason.contains("worker1"), "{reason}");
            assert!(
                reason.contains(&empty),
                "the PATH searched must be shown: {reason}"
            );
            assert!(
                reason.contains(&format!("Install {binary} on worker1 and re-run")),
                "{reason}"
            );
            assert!(
                !reason.contains("os error 2") && !reason.contains("not captured"),
                "neither old message may survive: {reason}"
            );
        }

        std::fs::remove_dir_all(&root).unwrap();
    }

    /// The binary comes from the projection, so a renamed vendor CLI follows the catalog.
    /// The test catalog names it `claude`, which is also the fallback -- so this asserts
    /// the lookup path exists rather than that the two happen to agree.
    #[test]
    fn the_harness_cli_name_comes_from_the_projection() {
        let catalog = crate::harnesses::catalog().unwrap();
        for (provider, harness) in [("openai", "codex"), ("anthropic", "claude")] {
            let projected = catalog
                .harnesses
                .iter()
                .find(|projection| projection.wire_name == harness)
                .map(|projection| projection.cli_binary.clone());
            assert_eq!(
                projected,
                Some(harness.to_owned()),
                "{provider}: the projection must state {harness}'s CLI binary"
            );
        }
        let endpoint = Endpoint {
            base: "https://ceremony.test".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let ceremony = Ceremony {
            endpoint: &endpoint,
            deadline: Instant::now() + Duration::from_secs(1_800),
            load_harnesses: &|_, _| Ok(None),
            identity: &Identity::Session,
            send: &|_, _, _| Ok(None),
            provider: "fixture-provider",
            machine: None,
            owner_user_id: None,
        };
        assert_eq!(
            harness_cli("nonesuch", &ceremony),
            Err("unsupported provider: nonesuch".to_owned())
        );
    }
}
