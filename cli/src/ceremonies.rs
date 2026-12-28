//! Interactive `setup` and `assimilate` ceremonies.

use std::fs;
use std::io::{self, Read, Write};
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
use crate::sign_in_terminal::SignInTerminal;

/// Onboarding ceremony for a provider command.
pub(crate) fn onboarding(command: &str) -> Option<Onboarding> {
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
/// Split out as a pure function because `dispatch::send` does its own I/O and cannot be
/// exercised from a unit test.
fn staging_path(ready: &serde_json::Value) -> Result<&str, String> {
    ready
        .get("stagingPath")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "onboarding did not return a staging path".to_owned())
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
    // Where the sign-in delivery file goes: Tightbeam's own directory.
    delivery_dir: PathBuf,
}

#[derive(Debug, PartialEq, Eq)]
struct StageFailure {
    reason: String,
    interrupted: bool,
}

impl From<&str> for StageFailure {
    fn from(reason: &str) -> Self {
        reason.to_owned().into()
    }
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

#[allow(clippy::too_many_arguments)]
pub fn onboard<S, H>(
    identity: &Identity,
    provider: &str,
    api_key: bool,
    daemon_credential: bool,
    account: bool,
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
        account,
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
    account: bool,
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
    if onboarding(provider) == Some(Onboarding::CursorApiKey) && !account {
        let cursor_machine = machine.clone().unwrap_or_else(this_host);
        cursor_prerequisite(&cursor_machine)?;
    }
    onboard_for_machine(
        identity,
        provider,
        api_key,
        daemon_credential,
        account,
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
    account: bool,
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
    let named_endpoint = implementation == Onboarding::NamedOpenAiEndpoint;
    let kind = if named_endpoint || api_key || daemon_credential {
        "apiKey"
    } else {
        "subscription"
    };
    // A machine-default subscription whose harness signs in to a login home
    // asks the gateway for one; released gateways name that source nativeCli.
    // An account sign-in always gets a login home.
    let native_source = native_onboard_source(provider, kind).filter(|_| !account);
    // The gateway prepared the sign-in home and removes it on cancel.
    let gateway_owns_staging = account || native_source.is_some();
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
        delivery_dir: crate::base_dir::resolve().join("onboarding"),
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
        run_api_key_onboarding(provider, machine, &ready["signIn"], &ceremony)
            .map_err(StageFailure::from)
    } else {
        // Every subscription sign-in is the step the harness adapter names.
        run_account_sign_in(&ready["signIn"], &ceremony)
    };

    if let Err(failure) = staged {
        if !gateway_owns_staging {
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
            if !gateway_owns_staging {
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
        Some(read_api_key(
            "local-openai",
            harnesses::packaged_provider("local-openai")
                .and_then(|(_, provider)| provider.key_variable.as_deref()),
        )?)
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
        let value = format!("Bearer {key}");
        if !header_value_sendable(&value) {
            return Err(invalid_api_key_format("local-openai", host));
        }
        request = request.set("authorization", &value);
    }
    match request.call() {
        Ok(response) => match response.into_string() {
            Ok(body) => parse_local_openai_models_body(&body),
            Err(error) => Err(format!(
                "the local-openai endpoint on {host} answered /models but its body could not be \
                 read: {}. Nothing was banked -- the local-openai credential on {host} is \
                 unchanged.",
                io_diagnostic(&error)
            )),
        },
        // With a key, the body is not shown: see `api_key_status_error`.
        Err(ureq::Error::Status(status, response)) => {
            let reason = match api_key {
                Some(_) => format!(". {}", rejection_reason(status)),
                None => match response.into_string() {
                    Ok(body) => format!(" {}.", body.trim()),
                    Err(error) => format!(" <unreadable response body: {error}>."),
                },
            };
            Err(format!(
                "the local-openai endpoint was rejected on {host}: HTTP {status}{reason} \
                 Nothing was banked -- the local-openai credential on {host} is unchanged."
            ))
        }
        Err(ureq::Error::Transport(error)) => Err(transport_error(error, "local-openai", host)),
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

/// Carry out the sign-in step a harness adapter named for one account's login
/// home. A program is the vendor's own sign-in, run interactively. A secret is
/// read from stdin and written into the login home in the adapter's format.
fn run_account_sign_in(
    step: &serde_json::Value,
    ceremony: &Ceremony<'_>,
) -> Result<(), StageFailure> {
    match step["method"].as_str() {
        Some("program") => {
            let argv = step["argv"]
                .as_array()
                .and_then(|argv| {
                    argv.iter()
                        .map(|arg| arg.as_str())
                        .collect::<Option<Vec<_>>>()
                })
                .filter(|argv| !argv.is_empty())
                .ok_or("the gateway returned a sign-in program without a command")?;
            let program = sign_in_program(argv[0], &search_path()).map_err(StageFailure::from)?;
            let mut command = ProcessCommand::new(program);
            command
                .args(&argv[1..])
                .stdin(Stdio::inherit())
                .stderr(Stdio::inherit());
            if let Some(env) = step["env"].as_object() {
                for (name, value) in env {
                    let value = value
                        .as_str()
                        .ok_or("the gateway returned a non-text sign-in environment value")?;
                    command.env(name, value);
                }
            }
            if let Some(unset) = step["unset"].as_array() {
                for name in unset.iter().filter_map(|name| name.as_str()) {
                    command.env_remove(name);
                }
            }
            let drive = SignInDrive::from_step(step);
            let mut emitted = false;
            let mut buffer = Vec::new();
            let outcome = supervise_teed(command, &drive, ceremony, &mut emitted, &mut buffer);

            // A sign-in that prints a deliverable (a URL, a device code) the
            // parser did not recognise still reaches the operator: any output
            // that was not an operator cancel is delivered as its raw tail.
            // The fallback never gates on vendor wording, because wording drift
            // is exactly what it exists to survive.
            let interrupted = matches!(&outcome, Err(error) if error.is_interrupted());
            if drive.deliverable.is_some() && !emitted && !interrupted {
                let text = String::from_utf8_lossy(&buffer);
                let tail = onboard_emit::raw_tail(&text, 4096);
                if !tail.is_empty() {
                    emit_delivery(ceremony, &Deliverable::RawTail { tail }, None);
                }
            }

            let status = outcome.map_err(StageFailure::from)?;
            let what = drive.label;
            if !status.success() {
                return Err(format!("{what} failed: {status}").into());
            }
            for path in step["expect"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|path| path.as_str())
            {
                sign_in_left_credential(Path::new(path), &what).map_err(StageFailure::from)?;
            }
            Ok(())
        }
        Some("secret") => {
            let path = step["path"]
                .as_str()
                .filter(|path| Path::new(path).is_absolute())
                .ok_or("the gateway returned a sign-in secret without an absolute path")?;
            if unsafe { libc::isatty(libc::STDIN_FILENO) } == 1 {
                let prompt = step["prompt"].as_str().unwrap_or("the secret");
                return Err(format!(
                    "pipe {prompt} on stdin, for example: printf '%s' \"$KEY\" | tightbeam onboard {} --account ...",
                    ceremony.provider
                )
                .into());
            }
            let secret = read_api_key_from(&mut io::stdin()).map_err(StageFailure::from)?;
            let bytes = account_secret_bytes(&step["template"], &secret)?;
            write_private_file(Path::new(path), &bytes).map_err(StageFailure::from)
        }
        _ => Err("the gateway returned an unsupported sign-in step"
            .to_owned()
            .into()),
    }
}

/// What one vendor sign-in prints that the operator may need while it runs: a
/// browser URL, or a device code the vendor then polls on. The adapter names it,
/// so no provider name is consulted here.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SignInDeliverable {
    BrowserUrl,
    DeviceCode,
}

/// How to supervise one sign-in program, as the adapter's spec describes it.
#[derive(Clone, Debug)]
struct SignInDrive {
    label: String,
    deliverable: Option<SignInDeliverable>,
    /// The vendor's own words the deliverable follows, as the adapter names them.
    deliverable_after: Option<String>,
    deliverable_timeout: Option<Duration>,
}

impl SignInDrive {
    fn from_step(step: &serde_json::Value) -> Self {
        Self {
            label: step["label"]
                .as_str()
                .filter(|label| !label.trim().is_empty())
                .unwrap_or("sign-in")
                .to_owned(),
            deliverable: match step["deliverable"].as_str() {
                Some("browserUrl") => Some(SignInDeliverable::BrowserUrl),
                Some("deviceCode") => Some(SignInDeliverable::DeviceCode),
                _ => None,
            },
            deliverable_after: step["deliverableAfter"]
                .as_str()
                .filter(|after| !after.is_empty())
                .map(str::to_owned),
            deliverable_timeout: step["deliverableTimeoutSeconds"]
                .as_u64()
                .map(Duration::from_secs),
        }
    }

    fn extract(&self, output: &str) -> Option<Deliverable> {
        match self.deliverable? {
            SignInDeliverable::BrowserUrl => {
                onboard_emit::extract_browser_url(output, self.deliverable_after.as_deref())
            }
            SignInDeliverable::DeviceCode => {
                onboard_emit::extract_device_code(output, self.deliverable_after.as_deref())
            }
        }
    }
}

/// A subscription on a harness whose registry entry signs in to a login home
/// names that source; released gateways call it nativeCli.
fn native_onboard_source(provider: &str, kind: &str) -> Option<&'static str> {
    (kind == "subscription" && harnesses::login_home_sign_in(provider)).then_some("nativeCli")
}

/// A bare program name is found on this host's search path before it runs, so
/// a missing vendor CLI is reported by name instead of as a raw spawn error.
fn sign_in_program(program: &str, search_path: &str) -> Result<PathBuf, String> {
    if program.contains('/') {
        return Ok(PathBuf::from(program));
    }
    preflight::on_path(program, search_path)
        .ok_or_else(|| preflight::missing_harness_cli(program, program, &this_host(), search_path))
}

/// The verdict on a sign-in whose adapter names the file it must leave behind:
/// the exit status AND that file, because a vendor login that is cancelled can
/// exit zero and write nothing. Reading the file answers "is there one", not
/// "does it work"; the gateway's finish step validates it.
fn sign_in_left_credential(path: &Path, what: &str) -> Result<(), String> {
    let staged = match fs::metadata(&path) {
        Ok(metadata) if metadata.len() > 0 => return Ok(()),
        Ok(_) => "left an empty credential file".to_owned(),
        Err(error) if error.kind() == io::ErrorKind::NotFound => "wrote no credential".to_owned(),
        Err(error) => format!("left a credential this host cannot read ({error})"),
    };
    // Named as the LIKELY cause: a cancelled login and a vendor failure that
    // also exits zero look the same from here.
    Err(format!(
        "{what} reported success but {staged} at {}. A vendor sign-in that is \
         cancelled can exit zero, so the likely cause is that the sign-in was \
         interrupted or declined. Nothing was banked -- the credential on this \
         host is unchanged. Re-run the ceremony.",
        path.display()
    ))
}

/// Render a sign-in secret into the adapter's template: every string equal to
/// `{{secret}}` becomes the secret.
fn account_secret_bytes(template: &serde_json::Value, secret: &str) -> Result<Vec<u8>, String> {
    fn fill(value: &mut serde_json::Value, secret: &str) {
        match value {
            serde_json::Value::String(text) if text == "{{secret}}" => *text = secret.to_owned(),
            serde_json::Value::Array(items) => items.iter_mut().for_each(|item| fill(item, secret)),
            serde_json::Value::Object(map) => map.values_mut().for_each(|item| fill(item, secret)),
            _ => {}
        }
    }
    if template.is_null() {
        return Err("the gateway returned a sign-in secret without a template".to_owned());
    }
    let mut value = template.clone();
    fill(&mut value, secret);
    match value {
        serde_json::Value::String(text) => Ok(text.into_bytes()),
        other => Ok(serde_json::to_vec(&other).expect("JSON value serializes")),
    }
}

fn write_private_file(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .map_err(|error| format!("could not write the sign-in to {}: {error}", path.display()))?;
    file.write_all(bytes)
        .map_err(|error| format!("could not write the sign-in to {}: {error}", path.display()))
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
    machine: Option<&str>,
    step: &serde_json::Value,
    ceremony: &Ceremony<'_>,
) -> Result<(), String> {
    let key = read_api_key(provider, step["keyVariable"].as_str())?;
    validate_api_key(&step["validate"], &key, machine, ceremony.deadline)?;
    run_api_key_step(step, &key, ceremony)
}

/// Stage a validated API key the way the harness adapter names: write it
/// through the step's template, or hand it to the step's program on stdin.
/// The key never reaches an argument or an environment variable.
fn run_api_key_step(
    step: &serde_json::Value,
    key: &str,
    ceremony: &Ceremony<'_>,
) -> Result<(), String> {
    match step["method"].as_str() {
        Some("secret") => {
            let path = step["path"]
                .as_str()
                .filter(|path| Path::new(path).is_absolute())
                .ok_or("the gateway returned an API-key step without an absolute path")?;
            let bytes = account_secret_bytes(&step["template"], key)?;
            write_private_file(Path::new(path), &bytes)
        }
        Some("program") if step["stdin"].as_str() == Some("secret") => {
            let argv = step["argv"]
                .as_array()
                .and_then(|argv| {
                    argv.iter()
                        .map(|arg| arg.as_str())
                        .collect::<Option<Vec<_>>>()
                })
                .filter(|argv| !argv.is_empty())
                .ok_or("the gateway returned an API-key program without a command")?;
            let program = sign_in_program(argv[0], &search_path())?;
            let mut command = ProcessCommand::new(program);
            // The program reads the key, so its output is not shown: a vendor
            // program may print what it was given when it fails.
            command
                .args(&argv[1..])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            if let Some(env) = step["env"].as_object() {
                for (name, value) in env {
                    let value = value
                        .as_str()
                        .ok_or("the gateway returned a non-text API-key environment value")?;
                    command.env(name, value);
                }
            }
            if let Some(unset) = step["unset"].as_array() {
                for name in unset.iter().filter_map(|name| name.as_str()) {
                    command.env_remove(name);
                }
            }
            let what = SignInDrive::from_step(step).label;
            let status = run_bounded(command, &what, ceremony.deadline, Some(key.as_bytes()))?;
            if !status.success() {
                return Err(format!(
                    "{what} failed: {status}. Its output is not shown because it may contain \
                     the key."
                ));
            }
            for path in step["expect"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|path| path.as_str())
            {
                sign_in_left_credential(Path::new(path), &what)?;
            }
            Ok(())
        }
        _ => Err(format!(
            "the gateway named no API-key step for {}; update the gateway to this CLI's version",
            ceremony.provider
        )),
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
fn read_api_key(provider: &str, variable: Option<&str>) -> Result<String, String> {
    if unsafe { libc::isatty(libc::STDIN_FILENO) } == 1 {
        return Err(api_key_needs_a_pipe(provider, variable));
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
/// `unnamed_machine`. The variable is the one the harness adapter names.
fn api_key_needs_a_pipe(provider: &str, variable: Option<&str>) -> String {
    let options = if onboarding(provider) == Some(Onboarding::NamedOpenAiEndpoint) {
        " --name NAME --endpoint URL"
    } else {
        ""
    };
    let command = format!("tightbeam onboard {provider}{options} --api-key");
    let source = match variable {
        Some(variable) => format!("printenv {variable}"),
        None => "cat <file holding the key>".to_owned(),
    };
    format!(
        "--api-key reads the key from stdin and will not read from a terminal, because a key \
         typed at a prompt ends up in your shell scrollback. Pipe it in instead, e.g.\n  \
         {source} | {command}"
    )
}

fn validation_request_id() -> String {
    let minted = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    format!("tightbeam-onboard-{}-{minted}", std::process::id())
}

/// The vendor's name for messages, from the adapter's check.
fn validation_name(check: &serde_json::Value) -> &str {
    check["name"].as_str().unwrap_or("the provider")
}

/// The model the check names: the operator's setting with the adapter's prefix
/// removed. A setting outside that prefix is not this vendor's model, so the
/// check is not made.
fn validation_model(
    check: &serde_json::Value,
    configured: Option<&str>,
) -> Result<Option<String>, String> {
    let rule = &check["model"];
    if rule.is_null() {
        return Ok(None);
    }
    let setting = rule["setting"].as_str().unwrap_or("the model setting");
    let prefix = rule["prefix"].as_str().unwrap_or("");
    let name = validation_name(check);
    let remedy = format!(
        "No authenticated request was made and nothing was banked. Set {setting} to a \
         {prefix}<model> selection and retry."
    );
    match configured {
        Some(configured) => configured
            .strip_prefix(prefix)
            .filter(|model| !model.is_empty())
            .map(|model| Some(model.to_owned()))
            .ok_or_else(|| {
                format!(
                    "{name} API-key validation is unverified because the configured model \
                     selection {configured:?} is not a {name} model. {remedy}"
                )
            }),
        None => Err(format!(
            "{name} API-key validation is unverified because no configured model selection \
             is available. {remedy}"
        )),
    }
}

/// Fill the check's placeholders in one text value.
fn validation_text(text: &str, key: &str, request_id: &str, model: Option<&str>) -> String {
    let basic = base64::engine::general_purpose::STANDARD.encode(format!("{key}:"));
    text.replace("{{secretBasic}}", &basic)
        .replace("{{secret}}", key)
        .replace("{{requestId}}", request_id)
        .replace("{{model}}", model.unwrap_or(""))
}

fn validation_body(
    value: &serde_json::Value,
    key: &str,
    request_id: &str,
    model: Option<&str>,
) -> serde_json::Value {
    match value {
        serde_json::Value::String(text) => {
            serde_json::Value::String(validation_text(text, key, request_id, model))
        }
        serde_json::Value::Array(items) => serde_json::Value::Array(
            items
                .iter()
                .map(|item| validation_body(item, key, request_id, model))
                .collect(),
        ),
        serde_json::Value::Object(map) => serde_json::Value::Object(
            map.iter()
                .map(|(name, item)| (name.clone(), validation_body(item, key, request_id, model)))
                .collect(),
        ),
        other => other.clone(),
    }
}

/// One authenticated call, made from THIS host, before anything is banked.
/// The harness adapter names the request (`validate` on its API-key step).
///
/// Made in-process with the HTTP client the CLI already carries, so the key never
/// reaches a command line -- not even a `curl` invocation this process would
/// spawn, which would put a billing credential in the process table.
fn validate_api_key(
    check: &serde_json::Value,
    key: &str,
    machine: Option<&str>,
    deadline: Instant,
) -> Result<(), String> {
    if !check.is_object() {
        return Err(
            "the gateway named no API-key check; update the gateway to this CLI's version"
                .to_owned(),
        );
    }
    let host = machine.map(str::to_owned).unwrap_or_else(this_host);
    let configured_model = check["model"]["setting"]
        .as_str()
        .and_then(optional_setting);
    let check = check.clone();
    let key = key.to_owned();
    validation_before_deadline(deadline, "API-key validation", move |remaining| {
        validate_api_key_with_timeout(&check, &key, &host, configured_model.as_deref(), remaining)
    })
}

fn validate_api_key_with_timeout(
    check: &serde_json::Value,
    key: &str,
    host: &str,
    configured_model: Option<&str>,
    timeout: Duration,
) -> Result<(), String> {
    let name = validation_name(check);
    let model = validation_model(check, configured_model)?;
    let request_id = validation_request_id();
    let url = check["url"]
        .as_str()
        .ok_or("the gateway returned an API-key check without a URL")?;
    let agent = validation_agent(timeout);
    let method = check["method"].as_str().unwrap_or("GET");
    let mut request = agent.request(method, &crate::provider_endpoints::url(url)?);
    for (header, value) in check["headers"].as_object().into_iter().flatten() {
        let value = value
            .as_str()
            .ok_or("the gateway returned a non-text API-key check header")?;
        let value = validation_text(value, key, &request_id, model.as_deref());
        if !header_value_sendable(&value) {
            return Err(invalid_api_key_format(name, host));
        }
        request = request.set(header, &value);
    }
    let response = if check["body"].is_null() {
        request.call()
    } else {
        let body = validation_body(&check["body"], key, &request_id, model.as_deref());
        request.send_string(&body.to_string())
    };

    match response {
        Ok(_response) => Ok(()),
        Err(ureq::Error::Status(status, _response)) => {
            Err(api_key_status_error(check, configured_model, status, host))
        }
        Err(ureq::Error::Transport(error)) => Err(transport_error(error, name, host)),
    }
}

/// Only the statuses the adapter names as a bad key blame the key; any other
/// refusal may be about the model or access.
///
/// The provider's response body is never shown. It answers a request that
/// carried the piped key, and providers echo the key, a prefix, a suffix or an
/// escaped copy of it in their own words; no masking can catch every form. The
/// status and our own reading of it say why instead.
fn api_key_status_error(
    check: &serde_json::Value,
    configured_model: Option<&str>,
    status: u16,
    host: &str,
) -> String {
    let name = validation_name(check);
    let rejects_key = match check["rejectedStatuses"].as_array() {
        Some(statuses) => statuses
            .iter()
            .any(|code| code.as_u64() == Some(status.into())),
        None => true,
    };
    if !rejects_key {
        let selection = configured_model.unwrap_or("<missing>");
        return format!(
            "{name} validation did not establish that the API key is invalid on {host}: \
             configured selection {selection:?} returned HTTP {status}. {} This may be a \
             model or access rejection. Nothing was banked and the {name} credential on \
             {host} is unchanged.",
            rejection_reason(status)
        );
    }

    format!(
        "the {name} API key was rejected on {host}: HTTP {status}. {} Nothing was \
         banked -- the {name} credential on {host} is unchanged.",
        rejection_reason(status)
    )
}

/// Our own words for a refusal status, standing in for the provider's body.
fn rejection_reason(status: u16) -> &'static str {
    match status {
        400 => "The provider refused the request as malformed.",
        401 => "The provider did not accept the piped input as a valid API key.",
        403 => "The provider refused access for this key.",
        404 => "The provider did not find what the request named.",
        429 => {
            "The provider refused the request for rate or quota limits; this can be a \
             temporary rate limit or an exhausted quota."
        }
        500..=599 => "The provider reported a server error; retry later.",
        _ => "The provider refused the request.",
    }
}

/// A header value the HTTP client can send: the same bytes its own check
/// allows (visible ASCII, space and tab). Checked before the request so input
/// no header can carry, such as a line break or non-ASCII text, is refused by
/// format; the client's own refusal would quote the whole header, key included.
fn header_value_sendable(value: &str) -> bool {
    value
        .bytes()
        .all(|byte| matches!(byte, b' ' | b'\t' | 0x21..=0x7E))
}

fn invalid_api_key_format(provider: &str, host: &str) -> String {
    format!(
        "invalid API key format: the piped input contains characters an API key cannot hold, \
         such as a line break or non-ASCII text, so it was not sent to {provider}. Pipe only \
         the key itself. Nothing was banked -- the {provider} credential on {host} is unchanged."
    )
}

/// A transport failure is reported by its kind and, for a network error, the
/// operating system's own reason. The client's message text is never shown:
/// it can quote the request's headers (key included) or bytes the server sent
/// back, such as a redirect location.
fn transport_error(error: ureq::Transport, provider: &str, host: &str) -> String {
    let mut reason = error.kind().to_string();
    if let Some(io_error) =
        std::error::Error::source(&error).and_then(|source| source.downcast_ref::<io::Error>())
    {
        reason = format!("{reason}, {}", io_diagnostic(io_error));
    }
    // Only these kinds fail before the provider is reached; any other kind may
    // come after the request (and the key) was sent.
    match error.kind() {
        ureq::ErrorKind::Dns
        | ureq::ErrorKind::ConnectionFailed
        | ureq::ErrorKind::ProxyConnect => unvalidated_api_key(provider, &reason, host),
        _ => format!(
            "API-key validation with {provider} could not be completed from {host}: {reason}. \
             Nothing was banked -- the {provider} credential on {host} is unchanged."
        ),
    }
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
/// STRUCTURED line on stdout when that is not a terminal. Every channel is best-effort and LOUD on failure -- a delivery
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
    let file_path = write_delivery_file(
        &ceremony.delivery_dir,
        ceremony.provider,
        minted,
        &file_json,
    );

    // 3. Structured stdout: the machine-readable line, pointing at the wake and the file. It is
    // for a program reading the output. At a terminal a person is reading, and the vendor's own
    // text above already shows them the link.
    if unsafe { libc::isatty(libc::STDOUT_FILENO) } == 1 {
        return;
    }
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
             (an older gateway, or a caller with no owner). The URL+code are in a delivery file in {}.",
            ceremony.delivery_dir.display()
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
    // expires loudly here and falls through to the still-written file below.
    match (ceremony.send)(ceremony.endpoint, &request, Some(ceremony.deadline)) {
        Ok(reply) => Notified::Waked {
            user_id: owner.to_owned(),
            wake_id: reply.as_ref().and_then(wake_id_of),
        },
        Err(error) => {
            eprintln!(
                "onboarding delivery: could NOT wake the operator ({owner}): {error}. The \
                 URL+code are in a delivery file in {}.",
                ceremony.delivery_dir.display()
            );
            Notified::NotNotified {
                reason: format!("wake failed: {error}"),
            }
        }
    }
}

/// Write the 0600 delivery file into `dir`, Tightbeam's `<base_dir>/onboarding`, so a sign-in
/// leaves nothing in the directory the operator ran it from.
/// Best-effort: a write failure is loud but does not fail the ceremony, since the wake
/// and the vendor's own output still carry the deliverable. Returns the path written, for the structured line.
fn write_delivery_file(
    dir: &Path,
    provider: &str,
    minted_ms: i64,
    contents: &str,
) -> Option<String> {
    let name = format!("onboard-delivery-{provider}-{minted_ms}.json");
    let path = dir.join(&name);
    // create_new (O_CREAT|O_EXCL): on Unix the mode argument is honored ONLY when the file is
    // created, so a create+truncate of an existing name would keep that file's old, possibly
    // world-readable mode. Refusing to reuse a name makes a non-0600 delivery file
    // unrepresentable -- a name collision (two deliveries in the same millisecond into one cwd)
    // becomes the loud named failure below, never a silent 0644.
    let open = fs::create_dir_all(dir).and_then(|()| {
        fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&path)
    });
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

/// Spawn a device-auth child with its stdout TEED, and drive it under the lease with
/// `attend_teed`. Forces the two things the tee needs and nothing provider-specific: a piped
/// stdout, and the child's own process group, so the lease watchdog can terminate the whole
/// ceremony group: a session on a private terminal when the operator is at one
/// (`SignInTerminal`), else setpgid as in `run_bounded_inner`. The setup is replicated because
/// the tee needs a custom `supervise` drive rather than the shared `attend`-only one. The caller
/// configures everything else (program, args, env, stdin, stderr).
///
/// The adapter's sign-in spec drives it: its label names the ceremony, and its
/// deliverable says what to parse out of the teed stdout and deliver mid-run.
/// The tests point it at a `/bin/sh` stub that replays a real capture.
fn supervise_teed(
    mut command: ProcessCommand,
    drive: &SignInDrive,
    ceremony: &Ceremony<'_>,
    emitted: &mut bool,
    buffer: &mut Vec<u8>,
) -> Result<ExitStatus, RunError> {
    command.stdout(Stdio::piped());
    let mut terminal = SignInTerminal::open(&mut command).map_err(|error| {
        RunError::from(format!(
            "could not open a terminal for {}: {error}",
            drive.label
        ))
    })?;
    if terminal.is_none() {
        unsafe {
            command.pre_exec(|| {
                if libc::setpgid(0, 0) == -1 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }

    supervise(command, &drive.label, ceremony.deadline, |supervised| {
        attend_teed(
            supervised,
            drive,
            ceremony,
            terminal.as_mut(),
            emitted,
            buffer,
        )
    })
    .map(|(_, status)| status)
}

/// `attend` with a teed stdout. Without a private terminal its job control is `attend`'s:
/// setpgid, the terminal handoff, the SIGCONT. With one, each pass also relays the operator's
/// keys to the child's terminal. The loop is `attend`'s -- the exact `exited?`/`interrupted?`/
/// `leader_exited`/`expired?`/`wait` ordering -- with one addition: the piped stdout is drained
/// each pass (and once more at exit) so the URL+code reach the operator while codex still polls.
/// No stdin secret is delivered; codex reads none for device-auth.
fn attend_teed(
    supervised: &mut Supervised,
    drive: &SignInDrive,
    ceremony: &Ceremony<'_>,
    mut terminal: Option<&mut SignInTerminal>,
    emitted: &mut bool,
    buffer: &mut Vec<u8>,
) -> Result<(), RunError> {
    // A child on a private terminal leads its own session already.
    let _handoff = if terminal.is_none() {
        let pgid = supervised.pgid();
        unsafe {
            libc::setpgid(pgid, pgid);
        }
        let handoff = TerminalHandoff::to(pgid);
        unsafe {
            libc::killpg(pgid, libc::SIGCONT);
        }
        handoff
    } else {
        None
    };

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
        if let Some(terminal) = terminal.as_deref_mut() {
            terminal.relay();
        }
        if let Some(out) = piped.as_mut() {
            tee_pump(out, drive, ceremony, emitted, buffer);
        }

        let leader_exited = supervised.exited()?;

        if let Some(error) = supervised.interrupted() {
            return Err(error);
        }

        if leader_exited {
            // A last drain: the bytes that carried the code may have landed between the final
            // pump and the exit.
            if let Some(terminal) = terminal.as_deref_mut() {
                terminal.relay();
            }
            if let Some(out) = piped.as_mut() {
                tee_pump(out, drive, ceremony, emitted, buffer);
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
    drive: &SignInDrive,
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
                    if let Some(deliverable) = drive.extract(&output) {
                        emit_delivery(ceremony, &deliverable, drive.deliverable_timeout);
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
struct VerifiedReleaseCli {
    executable: TemporaryFile,
    harklight_agent: Option<TemporaryFile>,
    version: String,
    tag: String,
    commit: String,
    package_name: String,
    sha256: String,
}

#[cfg(test)]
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
) -> Result<VerifiedReleaseCli, String> {
    fetch_verified_target_cli(fetcher, identity, DARWIN_AARCH64_TARGET)
}

fn release_target(target: &str) -> Result<(&str, &str, &str), String> {
    match target {
        "aarch64-apple-darwin" => Ok(("darwin", "aarch64", "arm64")),
        "x86_64-apple-darwin" => Ok(("darwin", "x86_64", "x64")),
        "aarch64-unknown-linux-gnu" => Ok(("linux", "aarch64", "arm64")),
        "x86_64-unknown-linux-gnu" => Ok(("linux", "x86_64", "x64")),
        _ => Err(format!("unsupported satellite release target: {target}")),
    }
}

fn fetch_verified_target_cli(
    fetcher: &mut dyn ReleaseAssetFetcher,
    identity: &ReleaseIdentity,
    target: &str,
) -> Result<VerifiedReleaseCli, String> {
    let (os, arch, cpu) = release_target(target)?;
    let package_name = format!(
        "tightbeam-{}-{os}-{arch}-{}.tgz",
        identity.version,
        &identity.commit[..7]
    );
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
            "release package SHA-256 mismatch for {package_name}: expected {expected_package_sha}, got {archive_sha}"
        ));
    }

    let archive = TemporaryFile::create("tightbeam-target-release", ".tgz", &archive_bytes)?;
    validate_archive_listing(&archive.path)?;
    let package_manifest = archive_member(&archive.path, "tightbeam/package.json")?;
    validate_target_package_manifest(&package_manifest, identity, os, cpu)?;
    let embedded_provenance = archive_member(&archive.path, "tightbeam/release-provenance.json")?;
    let embedded_identity = parse_local_release_identity(&embedded_provenance)?;
    if &embedded_identity != identity {
        return Err("release package provenance does not match the selected release".to_owned());
    }
    let executable_bytes = archive_member(&archive.path, "tightbeam/bin/tightbeam")?;
    if executable_bytes.is_empty() {
        return Err("release package contains an empty CLI executable".to_owned());
    }
    let sha256 = sha256_hex(&executable_bytes);
    let executable = TemporaryFile::create("tightbeam-target-cli", "", &executable_bytes)?;
    let harklight_agent = if crate::harklight_agent::BUNDLED {
        let bytes = archive_member(&archive.path, "tightbeam/libexec/harklight-agent")?;
        Some(TemporaryFile::create("tightbeam-target-agent", "", &bytes)?)
    } else {
        None
    };
    Ok(VerifiedReleaseCli {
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

fn validate_target_package_manifest(
    bytes: &[u8],
    identity: &ReleaseIdentity,
    os: &str,
    cpu: &str,
) -> Result<(), String> {
    let value: serde_json::Value = serde_json::from_slice(bytes)
        .map_err(|error| format!("release package manifest is invalid JSON: {error}"))?;
    let is_listed = |field: &str, expected: &str| {
        value
            .get(field)
            .and_then(serde_json::Value::as_array)
            .is_some_and(|values| values.iter().any(|value| value.as_str() == Some(expected)))
    };
    if value.get("name").and_then(serde_json::Value::as_str) != Some("tightbeam")
        || value.get("version").and_then(serde_json::Value::as_str)
            != Some(identity.version.as_str())
        || !is_listed("os", os)
        || !is_listed("cpu", cpu)
    {
        return Err(format!(
            "selected package is not the matching {os} {cpu} Tightbeam release"
        ));
    }
    Ok(())
}

fn validate_archive_listing(archive: &Path) -> Result<(), String> {
    let output = ProcessCommand::new("tar")
        .args(["-tzf", archive.to_str().unwrap_or_default()])
        .output()
        .map_err(|error| format!("cannot inspect release package archive: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "cannot inspect release package archive: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let listing = std::str::from_utf8(&output.stdout)
        .map_err(|error| format!("release package listing is not UTF-8: {error}"))?;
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
            return Err(format!("release package contains an unsafe path: {listed}"));
        }
        if !seen.insert(path.to_owned()) {
            return Err(format!(
                "release package contains a duplicate path: {listed}"
            ));
        }
    }
    for required in [
        "tightbeam/package.json",
        "tightbeam/release-provenance.json",
        "tightbeam/bin/tightbeam",
    ] {
        if !seen.contains(required) {
            return Err(format!("release package is missing {required}"));
        }
    }
    Ok(())
}

fn archive_member(archive: &Path, member: &str) -> Result<Vec<u8>, String> {
    let output = ProcessCommand::new("tar")
        .args(["-xOzf", archive.to_str().unwrap_or_default(), "--", member])
        .output()
        .map_err(|error| format!("cannot read {member} from release package: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "cannot read {member} from release package: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    if output.stdout.len() > MAX_RELEASE_ASSET_BYTES {
        return Err(format!("release package member is too large: {member}"));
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

impl AdapterPin {
    fn spec(&self) -> String {
        format!("{}@{}", self.package, self.version)
    }
}

/// Install adapter packages into a satellite's adapters directory. `--save-exact`
/// records the pin itself in the adapters manifest, so a later plain `npm install`
/// in that directory cannot float the packages again.
fn install_adapters_command(adapters_dir: &str, packages: &[String]) -> String {
    format!(
        "npm install --prefix {} --save-exact {}",
        remote_path(adapters_dir),
        packages
            .iter()
            .map(|package| shell_quote(package))
            .collect::<Vec<_>>()
            .join(" ")
    )
}

pub fn update_clients(identity: &Identity) -> Result<(), String> {
    let mut io = SystemIo;
    update_clients_with(&mut io, identity)
}

fn update_clients_with(io: &mut dyn CeremonyIo, identity: &Identity) -> Result<(), String> {
    let mut fetcher = HttpReleaseAssetFetcher::github();
    update_clients_with_fetcher(io, identity, &mut fetcher)
}

fn update_clients_with_fetcher(
    io: &mut dyn CeremonyIo,
    identity: &Identity,
    fetcher: &mut dyn ReleaseAssetFetcher,
) -> Result<(), String> {
    let request = dispatch::build_update_clients_request(identity);
    let response = io.dispatch(&request)?;
    let pins = adapter_pins(response.as_ref())?;
    let hosts = client_update_hosts(response)?;
    let current_version = env!("CARGO_PKG_VERSION");
    let mut failed = 0;

    for host in hosts {
        let cli = update_client_cli(io, &host, current_version, fetcher);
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
    fetcher: &mut dyn ReleaseAssetFetcher,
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
                let shipped = if remote_target == local_target_triple() {
                    ship_current_cli(io, false, &host.ssh, cli_bin)
                } else {
                    update_cross_target_cli(io, fetcher, &host.ssh, cli_bin, &remote_target)
                };
                match shipped {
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

/// Resolve only the running release: never latest, and never a source build.
fn update_cross_target_cli(
    io: &mut dyn CeremonyIo,
    fetcher: &mut dyn ReleaseAssetFetcher,
    ssh_dest: &str,
    cli_bin: &str,
    target: &str,
) -> Result<(), ExecFailure> {
    let identity = match current_release_identity(io) {
        Ok(identity) => identity,
        Err(packaged_error) => {
            let Some((tag, _, _)) = local_release_build(io).map_err(exec_failure)? else {
                return Err(exec_failure(format!(
                    "cross-target update requires an exact tagged release; {packaged_error}"
                )));
            };
            // Copied release CLIs carry a hash-bound build marker, rather than a package root.
            let bytes = fetcher
                .fetch(&tag, "release-provenance.json")
                .map_err(exec_failure)?;
            let identity = parse_local_release_identity(&bytes).map_err(exec_failure)?;
            if identity.tag != tag {
                return Err(exec_failure(
                    "published release tag differs from this CLI's build marker",
                ));
            }
            identity
        }
    };
    let artifact = fetch_verified_target_cli(fetcher, &identity, target).map_err(exec_failure)?;
    validate_cli_target(
        &fs::read(&artifact.executable.path).map_err(|e| exec_failure(e.to_string()))?,
        target,
    )
    .map_err(exec_failure)?;
    io.log(&format!(
        "[update-clients] selected {} from {} for {target}",
        artifact.package_name, artifact.tag
    ));
    let destination = format!("{cli_bin}/tightbeam");
    let snapshot = remote_cli_snapshot(io, ssh_dest, &destination)?;
    // The archive provenance pins the build; the staged hash and executable version
    // must match before the existing atomic promotion runs.
    ship_cli_binary(
        io,
        false,
        ssh_dest,
        cli_bin,
        false,
        &artifact.executable.path,
        &artifact.version,
        Some(&artifact.sha256),
        Some(&snapshot),
    )?;
    // Check the promoted bytes before installing the companion. Commit the build
    // marker only after both succeed, so a failed companion install can be retried.
    let promoted = remote_cli_snapshot(io, ssh_dest, &destination)?;
    if !matches!(&promoted, RemoteCliSnapshot::Present { version, sha256, .. }
        if version == &artifact.version && sha256 == &artifact.sha256)
    {
        return Err(exec_failure(
            "promoted CLI version/hash readback differs from the selected release",
        ));
    }
    if let Some(agent) = &artifact.harklight_agent {
        ship_harklight_agent(io, false, ssh_dest, cli_bin, &agent.path)?;
    }
    write_build_marker(
        io,
        false,
        ssh_dest,
        cli_bin,
        &artifact.tag,
        &artifact.sha256,
    )?;
    let installed = remote_cli_snapshot(io, ssh_dest, &destination)?;
    let expected = RemoteCliSnapshot::Present {
        version: artifact.version,
        sha256: artifact.sha256,
        build: tag_build(&artifact.tag).map_err(exec_failure)?,
    };
    if installed != expected {
        return Err(exec_failure(
            "installed CLI version/build/hash readback differs from the selected release",
        ));
    }
    Ok(())
}

/// Check the executable's native header as well as its package's os/cpu metadata.
fn validate_cli_target(bytes: &[u8], target: &str) -> Result<(), String> {
    let valid = match target {
        "aarch64-apple-darwin" | "x86_64-apple-darwin" => {
            let cpu = if target.starts_with("aarch64") {
                0x0100000cu32
            } else {
                0x01000007u32
            };
            bytes.get(..4) == Some(&[0xcf, 0xfa, 0xed, 0xfe])
                && bytes.get(4..8) == Some(cpu.to_le_bytes().as_slice())
        }
        "aarch64-unknown-linux-gnu" | "x86_64-unknown-linux-gnu" => {
            let machine = if target.starts_with("aarch64") {
                183u16
            } else {
                62u16
            };
            bytes.get(..6) == Some(&[0x7f, b'E', b'L', b'F', 2, 1])
                && bytes.get(18..20) == Some(machine.to_le_bytes().as_slice())
        }
        _ => false,
    };
    if valid {
        Ok(())
    } else {
        Err(format!("release CLI executable does not target {target}"))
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

    let packages = pins.iter().map(AdapterPin::spec).collect::<Vec<_>>();
    let install = install_adapters_command(&adapters_dir, &packages);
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
        // The same pins `update-clients` applies. Reading them writes nothing, so a
        // dry run prints the versions the real run would install.
        let request = dispatch::build_update_clients_request(&args.identity);
        let pins = io
            .dispatch(&request)
            .and_then(|response| adapter_pins(response.as_ref()))
            .map_err(|message| ExecFailure {
                message,
                stdout: String::new(),
                stderr: String::new(),
                status: None,
                timed_out: false,
            })?;
        let packages = args
            .harnesses
            .iter()
            .map(|name| {
                let package = &catalog
                    .harnesses
                    .iter()
                    .find(|harness| harness.wire_name == *name)
                    .expect("harnesses were validated")
                    .install_package;
                // The gateway pins every npm adapter it launches; a package it does
                // not pin has no version to hold.
                match pins.iter().find(|pin| pin.package == *package) {
                    Some(pin) => pin.spec(),
                    None => package.clone(),
                }
            })
            .collect::<Vec<_>>();
        ssh(
            io,
            dry_run,
            &args.ssh_dest,
            &install_adapters_command(&format!("{resolved_base}/adapters"), &packages),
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
                &format!(
                    "shasum -a 256 {path} 2>/dev/null || sha256sum {path}",
                    path = remote_path(&staged_cli)
                ),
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
/// packaged release, or from a copy whose build marker names it (the copy the
/// gateway installs in `<base-dir>/bin`, or a shipped satellite CLI). A source
/// build has neither and compares by version alone.
fn local_release_build(io: &dyn CeremonyIo) -> Result<Option<(String, u64, String)>, String> {
    let executable = io.current_exe()?;
    let packaged = executable
        .parent()
        .and_then(Path::parent)
        .is_some_and(|root| root.join("release-provenance.json").exists());
    if !packaged {
        return marked_release_build(&executable);
    }
    let identity = current_release_identity(io)?;
    let Some(build) = tag_build(&identity.tag)? else {
        return Ok(None);
    };
    let bytes = fs::read(&executable)
        .map_err(|error| format!("cannot read this CLI to hash it: {error}"))?;
    Ok(Some((identity.tag, build, sha256_hex(&bytes))))
}

/// The release build named by the build marker beside `executable`, when that
/// marker names this very binary.
fn marked_release_build(executable: &Path) -> Result<Option<(String, u64, String)>, String> {
    let Some(marker) = executable.parent().map(|bin| bin.join(BUILD_MARKER)) else {
        return Ok(None);
    };
    let line = match fs::read_to_string(&marker) {
        Ok(contents) => contents.lines().next().unwrap_or_default().to_owned(),
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(format!("cannot read this CLI's build marker: {error}")),
    };
    let bytes = fs::read(executable)
        .map_err(|error| format!("cannot read this CLI to hash it: {error}"))?;
    let sha256 = sha256_hex(&bytes);
    let Some(build) = marker_build(Some(&line), &sha256)? else {
        return Ok(None);
    };
    let tag = line
        .split_whitespace()
        .next()
        .unwrap_or_default()
        .to_owned();
    Ok(Some((tag, build, sha256)))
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
            "if [ -L {destination} ] || [ ! -f {destination} ] || [ ! -x {destination} ]; then echo 'satellite CLI changed during refresh' >&2; exit 73; fi; actual=$({{ shasum -a 256 {destination} 2>/dev/null || sha256sum {destination}; }} | awk '{{print $1}}'); if [ \"$actual\" != {} ]; then echo 'satellite CLI changed during refresh' >&2; exit 73; fi",
            shell_quote(sha256)
        ),
    };
    // Keep a persistent lock inode and acquire its
    // kernel lock through a descriptor opened by this shell. The descriptor is
    // inherited by child commands, so an interrupted shell cannot release the
    // lock while a surviving promotion child can still mutate the destination.
    let locked_promotion = format!("{state_check}; mv -f {staged} {destination}");
    format!(
        "set -eu; lock={lock}; if [ -L \"$lock\" ] || {{ [ -e \"$lock\" ] && [ ! -f \"$lock\" ]; }}; then echo 'satellite CLI refresh lock is not a regular file' >&2; exit 73; fi; exec 9>>\"$lock\"; case \"$(uname -s)\" in Darwin) /usr/bin/lockf -s -t 0 9 ;; Linux) flock -n 9 ;; *) echo 'unsupported satellite lock platform' >&2; exit 73 ;; esac; {locked_promotion}"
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
    fn a_rejected_key_is_never_echoed_from_the_provider_body_or_the_request() {
        // Providers echo a prefix, a suffix or an escaped copy; none may reach
        // the operator.
        let echoed = format!(
            r#"{{"error":{{"message":"Incorrect API key provided: {}****{}. Key {:?}.","code":"invalid_api_key"}}}}"#,
            &SENTINEL_KEY[..4],
            &SENTINEL_KEY[SENTINEL_KEY.len() - 4..],
            SENTINEL_KEY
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
        assert!(error.contains("not accept the piped input"), "{error}");
        assert!(!error.contains("Incorrect API key"), "{error}");
        assert!(
            !error.contains(&SENTINEL_KEY[SENTINEL_KEY.len() - 4..]),
            "{error}"
        );
        assert!(error.contains("Nothing was banked"), "{error}");

        // Input no HTTP header can carry is refused by format, not quoted.
        let multiline = "{\n  \"OPENAI_API_KEY\": \"SENTINEL-multiline-0123\"\n}";
        let error = validate_local_openai_endpoint_with_timeout(
            "http://127.0.0.1:9",
            Some(multiline),
            "fixture-host",
            Duration::from_secs(5),
        )
        .unwrap_err();
        assert!(error.starts_with("invalid API key format"), "{error}");
        assert!(!error.contains("SENTINEL"), "{error}");
        assert!(!error.contains("OPENAI_API_KEY"), "{error}");

        // Transport errors never carry the client's text, which can quote what
        // the server sent back (here a redirect location).
        let endpoint = serve_once(
            "302 Found\r\nlocation: http://[SENTINEL-redirect",
            String::new(),
        );
        let error = validate_local_openai_endpoint_with_timeout(
            &endpoint,
            Some(SENTINEL_KEY),
            "fixture-host",
            Duration::from_secs(5),
        )
        .unwrap_err();
        assert!(error.contains("could not be completed"), "{error}");
        assert!(!error.contains("SENTINEL"), "{error}");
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

    /// Serializes the tests that drive `emit_delivery`, because each points `delivery_dir` at
    /// the process-wide current directory (the shared crate root under `cargo test`) and each such
    /// test globs + deletes `onboard-delivery-openai-*.json` to clean up. Without this lock two of
    /// them running in parallel delete each other's file mid-run. Poison is ignored: a panicking
    /// assertion in one test must surface as that test's failure, not as a poison error masking it
    /// in the next.
    static DELIVERY_CWD_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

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

    fn model_check() -> serde_json::Value {
        serde_json::json!({
            "name": "Fixture Vendor",
            "model": {"setting": "TIGHTBEAM_DEFAULT_MODEL", "prefix": "fixture/"},
            "rejectedStatuses": [401]
        })
    }

    #[test]
    fn a_check_naming_a_model_follows_the_configured_selection() {
        let check = model_check();
        assert_eq!(
            validation_model(&check, Some("fixture/synthetic-alpha")),
            Ok(Some("synthetic-alpha".to_owned()))
        );
        assert_eq!(validation_model(&serde_json::json!({}), None), Ok(None));

        for configured in [None, Some("local-lab/synthetic-alpha"), Some("fixture/")] {
            let error = validation_model(&check, configured).unwrap_err();
            assert!(error.contains("unverified"), "{error}");
            assert!(
                error.contains("No authenticated request was made"),
                "{error}"
            );
            assert!(error.contains("nothing was banked"), "{error}");
            assert!(error.contains("fixture/<model>"), "{error}");
        }
    }

    #[test]
    fn only_the_statuses_the_adapter_names_blame_the_key() {
        let check = model_check();
        for status in [400, 403, 404, 422] {
            let error = api_key_status_error(&check, Some("fixture/a"), status, "fixture-host");
            assert!(
                error.contains("may be a model or access rejection"),
                "{error}"
            );
            assert!(!error.contains("API key was rejected"), "{error}");
        }
        let invalid = api_key_status_error(&check, Some("fixture/a"), 401, "fixture-host");
        assert!(invalid.contains("API key was rejected"), "{invalid}");

        // Without a list, any refusal is the key's.
        let any = api_key_status_error(&serde_json::json!({"name": "v"}), None, 403, "h");
        assert!(any.contains("API key was rejected"), "{any}");
    }

    #[test]
    fn a_sign_in_program_runs_the_named_path_or_a_found_bare_name() {
        assert_eq!(
            sign_in_program("/fixture/tool chain/claude", ""),
            Ok(PathBuf::from("/fixture/tool chain/claude"))
        );
        let missing = sign_in_program("no-such-vendor-cli", "/nonexistent").unwrap_err();
        assert!(missing.contains("no-such-vendor-cli"), "{missing}");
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
                            "leaseTtlMs": 300_000,
                            "signIn": {
                                "method": "program",
                                "argv": ["codex", "login", "--device-auth"],
                                "env": {"CODEX_HOME": staging},
                                "unset": [],
                                "label": "codex device-code login",
                                "deliverable": "deviceCode"
                            }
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
    fn a_sign_in_that_exits_zero_without_its_credential_is_a_failure() {
        let staging = std::env::temp_dir().join(format!(
            "tightbeam-codex-artifact-{}-{:?}",
            std::process::id(),
            thread::current().id()
        ));
        let _ = fs::remove_dir_all(&staging);
        // What a cancelled device-code login actually leaves behind.
        fs::create_dir_all(staging.join("log")).unwrap();
        fs::create_dir_all(staging.join("tmp")).unwrap();
        let credential = staging.join("auth.json");

        let error = sign_in_left_credential(&credential, "codex device-code login").unwrap_err();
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
        fs::write(&credential, b"").unwrap();
        let empty = sign_in_left_credential(&credential, "codex device-code login").unwrap_err();
        assert!(empty.contains("empty credential file"), "{empty}");

        fs::write(&credential, b"{\"tokens\":{}}").unwrap();
        assert_eq!(
            sign_in_left_credential(&credential, "codex device-code login"),
            Ok(())
        );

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
    /// `emit_delivery` writes a 0600 delivery file into the tests' `delivery_dir` (the crate root
    /// under `cargo test`). A test that drives `emit_delivery` snapshots this set before and after
    /// so it removes only what it created, never a neighbour test's artifact.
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

    /// The sign-in spec the codex adapter returns, pointed at a stub.
    fn codex_like_step(stub: &Path, staging: &Path) -> serde_json::Value {
        serde_json::json!({
            "method": "program",
            "argv": [stub.to_string_lossy(), "login", "--device-auth"],
            "env": {"CODEX_HOME": staging.to_string_lossy()},
            "unset": [],
            "label": "codex device-code login",
            "deliverable": "deviceCode",
            "deliverableAfter": "one-time code",
            "deliverableTimeoutSeconds": 900,
            "expect": [staging.join("auth.json").to_string_lossy()],
        })
    }

    fn device_code_drive() -> SignInDrive {
        SignInDrive {
            label: "codex device-code login".to_owned(),
            deliverable: Some(SignInDeliverable::DeviceCode),
            deliverable_after: Some("one-time code".to_owned()),
            deliverable_timeout: Some(Duration::from_secs(900)),
        }
    }

    /// A device-code sign-in delivers the device code and banks the credential.
    ///
    /// This drives the LITERAL `run_account_sign_in` with a codex-shaped adapter spec against a
    /// codex stub, so every hop runs as one behavior path: `sign_in_program` -> `supervise_teed` ->
    /// `attend_teed` -> `tee_pump` -> `extract_device_code` -> `emit_delivery` -> operator wake
    /// + `write_delivery_file` (0600) -> the structured line -> `sign_in_left_credential`. The
    /// stub replays the real codex 0.146.0 device-auth capture to its teed stdout, then banks a
    /// non-empty `auth.json` into `$CODEX_HOME` and exits 0, so the delivery must fire mid-run AND
    /// the leg must return Ok. Asserting the delivery FILE's mode and contents -- not just the
    /// wake -- is what makes `write_delivery_file` a proven step of this path, not an inferred one.
    #[test]
    fn a_device_code_sign_in_delivers_the_code_and_banks_the_credential() {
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
        // $CODEX_HOME and exit 0 -- exactly the success shape sign_in_left_credential accepts.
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
            delivery_dir: std::env::current_dir().unwrap(),
        };

        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        let before = openai_delivery_files(&cwd);

        let result = run_account_sign_in(&codex_like_step(&stub, &staging), &ceremony);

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
            delivery_dir: std::env::current_dir().unwrap(),
        };

        let mut emitted = false;
        let mut buffer = Vec::<u8>::new();
        let status = supervise_teed(
            command,
            &device_code_drive(),
            &ceremony,
            &mut emitted,
            &mut buffer,
        )
        .unwrap();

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

        let written = write_delivery_file(&cwd, "openai", minted, "{\"secret\":\"VG6S-L35ON\"}");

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
    /// `run_account_sign_in`, and proves the raw tail still reaches the operator wake and the
    /// local file.
    #[test]
    fn a_drifted_sign_in_block_records_the_raw_tail_without_vendor_wording() {
        use std::os::unix::fs::PermissionsExt;
        // A plausible future codex format our extractor cannot parse (no "one-time code" marker)
        // and which contains neither phrase the old gate keyed on. Synthetic by necessity: it is
        // a format that does not exist yet -- the drift the fallback is built to survive.
        let drift = "To finish signing in, open https://auth.openai.com/activate and type the pairing key: WXYZ-1234";
        assert!(
            onboard_emit::extract_device_code(drift, Some("one-time code")).is_none(),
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
            delivery_dir: std::env::current_dir().unwrap(),
        };

        let _cwd_guard = DELIVERY_CWD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let cwd = std::env::current_dir().unwrap();
        let before = openai_delivery_files(&cwd);

        let result = run_account_sign_in(&codex_like_step(&stub, &staging), &ceremony);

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
            delivery_dir: std::env::current_dir().unwrap(),
        };

        let mut emitted = false;
        let mut buffer = Vec::<u8>::new();
        let started = Instant::now();
        let error = supervise_teed(
            command,
            &device_code_drive(),
            &ceremony,
            &mut emitted,
            &mut buffer,
        )
        .unwrap_err();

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
            delivery_dir: std::env::current_dir().unwrap(),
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
                .contains("not the matching darwin arm64")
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
    fn untagged_cross_target_update_does_not_ship() {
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
        assert!(io.logs[0].contains("exact tagged release"));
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

    /// The width deliberately fits the current 109-character token, but is not a capture
    /// gate. Capture owns provider shape; the pty owns presentation.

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

    /// `update-clients` against a real ssh satellite (a local sshd) and a local
    /// HTTP release server. The satellite's `uname -sm` is answered by a stub so
    /// it can report another target; that target's executable is a native ELF
    /// header for Linux aarch64 whose body the satellite's shell runs as a script.
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    struct SatelliteIo {
        executable: PathBuf,
        ssh_config: PathBuf,
        logs: Vec<String>,
        hosts: serde_json::Value,
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    impl CeremonyIo for SatelliteIo {
        fn log(&mut self, message: &str) {
            self.logs.push(message.to_owned());
            eprintln!("{message}");
        }

        fn warn(&mut self, message: &str) {
            self.logs.push(message.to_owned());
            eprintln!("WARNING: {message}");
        }

        fn exec(
            &mut self,
            file: &str,
            args: &[String],
            timeout: Duration,
        ) -> Result<String, ExecFailure> {
            let mut args = args.to_vec();
            if file == "ssh" || file == "scp" {
                args.splice(0..0, ["-F".to_owned(), self.ssh_config.display().to_string()]);
            }
            SystemIo.exec(file, &args, timeout)
        }

        fn dispatch(&mut self, _request: &RequestSpec) -> Result<Option<serde_json::Value>, String> {
            Ok(Some(serde_json::json!({ "hosts": self.hosts })))
        }

        fn current_exe(&self) -> Result<PathBuf, String> {
            Ok(self.executable.clone())
        }
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    type ServedAssets = std::sync::Arc<std::sync::Mutex<std::collections::HashMap<String, Vec<u8>>>>;

    /// Serves `assets` by request path until the test process exits, recording each path.
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    fn serve_release_paths(
        assets: ServedAssets,
    ) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
        use std::io::BufRead;
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let requests = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let seen = requests.clone();
        thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { continue };
                let mut reader = io::BufReader::new(stream.try_clone().unwrap());
                let mut first = String::new();
                reader.read_line(&mut first).unwrap();
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" {
                        break;
                    }
                }
                let path = first.split_whitespace().nth(1).unwrap_or_default().to_owned();
                seen.lock().unwrap().push(path.clone());
                match assets.lock().unwrap().get(&path) {
                    Some(bytes) => {
                        write!(
                            stream,
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            bytes.len()
                        )
                        .unwrap();
                        stream.write_all(bytes).unwrap();
                    }
                    None => stream
                        .write_all(
                            b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        )
                        .unwrap(),
                }
                stream.flush().unwrap();
            }
        });
        (format!("http://{address}"), requests)
    }

    /// A satellite reachable as `satellite` through `ssh -F <dir>/ssh_config`.
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    struct LocalSatellite {
        dir: TestDirectory,
        sshd: std::process::Child,
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    impl Drop for LocalSatellite {
        fn drop(&mut self) {
            let _ = self.sshd.kill();
            let _ = self.sshd.wait();
        }
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    fn start_local_satellite() -> LocalSatellite {
        use std::os::unix::fs::PermissionsExt;

        let dir = TestDirectory::new("update-clients-satellite");
        let root = dir.0.clone();
        for sub in ["home", "tmp", "stubs", "base/bin"] {
            fs::create_dir_all(root.join(sub)).unwrap();
        }
        for key in ["host_key", "user_key"] {
            let status = ProcessCommand::new("ssh-keygen")
                .args(["-q", "-t", "ed25519", "-N", ""])
                .arg("-f")
                .arg(root.join(key))
                .status()
                .unwrap();
            assert!(status.success(), "ssh-keygen failed");
        }
        let port = {
            let socket = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            socket.local_addr().unwrap().port()
        };
        let host_key = fs::read_to_string(root.join("host_key.pub")).unwrap();
        fs::write(
            root.join("known_hosts"),
            format!("[127.0.0.1]:{port} {host_key}"),
        )
        .unwrap();
        let user = String::from_utf8(ProcessCommand::new("id").arg("-un").output().unwrap().stdout)
            .unwrap();
        let r = root.display();
        fs::write(
            root.join("ssh_config"),
            format!(
                "Host satellite\n  HostName 127.0.0.1\n  Port {port}\n  User {}\n  IdentityFile {r}/user_key\n  IdentitiesOnly yes\n  UserKnownHostsFile {r}/known_hosts\n",
                user.trim()
            ),
        )
        .unwrap();
        // `uname -sm` answers the target file's contents while it exists.
        let real_uname = String::from_utf8(
            ProcessCommand::new("sh")
                .args(["-c", "command -v uname"])
                .output()
                .unwrap()
                .stdout,
        )
        .unwrap();
        let stub = root.join("stubs/uname");
        fs::write(
            &stub,
            format!(
                "#!/bin/sh\nif [ \"$1\" = -sm ] && [ -f {r}/target ]; then cat {r}/target; exit 0; fi\nexec {} \"$@\"\n",
                real_uname.trim()
            ),
        )
        .unwrap();
        fs::set_permissions(&stub, fs::Permissions::from_mode(0o755)).unwrap();
        // This x86_64 satellite stands in for an aarch64 one: a preloaded execve
        // shim, like a binfmt registration, hands Linux aarch64 ELF files to
        // /bin/sh, which runs the fixture's script body after its native header.
        fs::write(
            root.join("aarch64-loader.c"),
            r#"#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef int (*execve_fn)(const char *, char *const[], char *const[]);
int execve(const char *path, char *const argv[], char *const envp[]) {
    execve_fn real = (execve_fn)dlsym(RTLD_NEXT, "execve");
    unsigned char header[20];
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, header, sizeof header);
        close(fd);
        if (n == 20 && memcmp(header, "\x7f" "ELF\x02\x01", 6) == 0 && header[18] == 183 && header[19] == 0) {
            int argc = 0;
            while (argv[argc]) argc++;
            char **args = calloc(argc + 2, sizeof *args);
            args[0] = "/bin/sh";
            args[1] = (char *)path;
            for (int i = 1; i < argc; i++) args[i + 1] = argv[i];
            return real("/bin/sh", args, envp);
        }
    }
    return real(path, argv, envp);
}
"#,
        )
        .unwrap();
        let compiled = ProcessCommand::new("cc")
            .args(["-shared", "-fPIC", "-o"])
            .arg(root.join("aarch64-loader.so"))
            .arg(root.join("aarch64-loader.c"))
            .arg("-ldl")
            .status()
            .unwrap();
        assert!(compiled.success(), "cc could not build the aarch64 loader shim");
        fs::write(
            root.join("sshd_config"),
            format!(
                "Port {port}\nListenAddress 127.0.0.1\nHostKey {r}/host_key\nAuthorizedKeysFile {r}/user_key.pub\nStrictModes no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nUsePAM no\nPidFile none\nSetEnv HOME={r}/home TMPDIR={r}/tmp LD_PRELOAD={r}/aarch64-loader.so \"PATH={r}/stubs:{}\"\nSubsystem sftp internal-sftp\n",
                std::env::var("PATH").unwrap()
            ),
        )
        .unwrap();
        let sshd = ["/usr/sbin/sshd", "/usr/bin/sshd"]
            .into_iter()
            .find(|path| Path::new(path).exists())
            .expect("an sshd binary for the local satellite");
        let child = ProcessCommand::new(sshd)
            .arg("-D")
            .arg("-f")
            .arg(root.join("sshd_config"))
            .arg("-E")
            .arg(root.join("sshd.log"))
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(30);
        while std::net::TcpStream::connect(("127.0.0.1", port)).is_err() {
            assert!(Instant::now() < deadline, "local sshd did not listen");
            thread::sleep(Duration::from_millis(200));
        }
        LocalSatellite { dir, sshd: child }
    }

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    #[test]
    #[ignore = "E2E: needs sshd and TB_UPDATE_CLIENTS_CLI, the tightbeam binary built from this checkout"]
    fn update_clients_installs_the_exact_release_on_another_target_and_copies_itself_on_the_same_target(
    ) {
        use std::os::unix::fs::PermissionsExt;

        let cli = PathBuf::from(
            std::env::var_os("TB_UPDATE_CLIENTS_CLI")
                .expect("set TB_UPDATE_CLIENTS_CLI to the tightbeam binary built from this checkout"),
        );
        let version = env!("CARGO_PKG_VERSION");
        let tag = format!("v{version}+2476");
        let commit = "b".repeat(40);
        let provenance = serde_json::json!({
            "format": "tightbeam-release-provenance/v1",
            "repository": RELEASE_REPOSITORY,
            "tag": tag,
            "commit": commit
        });

        // The gateway's packaged CLI: this checkout's binary inside a release root.
        let gateway = TestDirectory::new("update-clients-gateway");
        let gateway_cli = gateway.0.join("tightbeam/bin/tightbeam");
        fs::create_dir_all(gateway_cli.parent().unwrap()).unwrap();
        fs::copy(&cli, &gateway_cli).unwrap();
        fs::write(
            gateway.0.join("tightbeam/release-provenance.json"),
            serde_json::to_vec(&provenance).unwrap(),
        )
        .unwrap();
        let gateway_sha = sha256_hex(&fs::read(&gateway_cli).unwrap());
        // A bundled build ships its Harklight Agent beside the CLI.
        let gateway_agent = b"#!/bin/sh\necho gateway-target agent\n";
        let target_agent = b"#!/bin/sh\necho aarch64 agent\n";
        let bundled = crate::harklight_agent::BUNDLED;
        if bundled {
            fs::create_dir_all(gateway.0.join("tightbeam/libexec")).unwrap();
            fs::write(gateway.0.join("tightbeam/libexec/harklight-agent"), gateway_agent).unwrap();
        }

        // The same release's Linux aarch64 package. Its executable carries a real
        // ELF64 little-endian aarch64 header (e_machine 183 at offset 18); the
        // satellite's loader shim runs the script after it with /bin/sh.
        let mut aarch64 = vec![0x7f, b'E', b'L', b'F', 2, 1, b'\n', b'#'];
        aarch64.resize(18, b'#');
        aarch64.extend_from_slice(&183u16.to_le_bytes());
        aarch64.extend_from_slice(
            format!("\ncase \"$1\" in version) printf '%s\\n' {version} ;; *) exit 2 ;; esac\n")
                .as_bytes(),
        );
        let aarch64_sha = sha256_hex(&aarch64);
        let package_name = format!("tightbeam-{version}-linux-aarch64-{}.tgz", &commit[..7]);
        let staging = TestDirectory::new("update-clients-package");
        let root = staging.0.join("tightbeam");
        fs::create_dir_all(root.join("bin")).unwrap();
        fs::write(root.join("bin/tightbeam"), &aarch64).unwrap();
        if bundled {
            fs::create_dir_all(root.join("libexec")).unwrap();
            fs::write(root.join("libexec/harklight-agent"), target_agent).unwrap();
        }
        fs::set_permissions(root.join("bin/tightbeam"), fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(
            root.join("package.json"),
            serde_json::to_vec(&serde_json::json!({
                "name": "tightbeam", "version": version, "os": ["linux"], "cpu": ["arm64"]
            }))
            .unwrap(),
        )
        .unwrap();
        fs::write(
            root.join("release-provenance.json"),
            serde_json::to_vec(&provenance).unwrap(),
        )
        .unwrap();
        let archive_path = staging.0.join("package.tgz");
        assert!(ProcessCommand::new("tar")
            .arg("-czf")
            .arg(&archive_path)
            .arg("-C")
            .arg(&staging.0)
            .arg("tightbeam")
            .status()
            .unwrap()
            .success());
        let archive = fs::read(&archive_path).unwrap();
        // SHA256SUMS always names the published archive.
        let archive_sha = sha256_hex(&archive);
        let encoded = url_path_segment(&tag);
        assert!(encoded.contains("%2B"), "{encoded}");
        let download = |name: &str| format!("/releases/download/{encoded}/{name}");
        let release = |archive: Vec<u8>| {
            std::collections::HashMap::from([
                (
                    download("release-provenance.json"),
                    serde_json::to_vec(&serde_json::json!({
                        "repository": RELEASE_REPOSITORY,
                        "tag": tag,
                        "commit": commit,
                        "workflow": "ci.yml#release-assets",
                        "assets": [package_name],
                        "checksums": "SHA256SUMS"
                    }))
                    .unwrap(),
                ),
                (
                    download("SHA256SUMS"),
                    format!("{archive_sha}  {package_name}\n").into_bytes(),
                ),
                (download(&package_name), archive),
            ])
        };
        let mut tampered = archive.clone();
        tampered.extend_from_slice(b"not the published bytes");
        let served: ServedAssets = std::sync::Arc::new(std::sync::Mutex::new(release(tampered)));
        let (base_url, requests) = serve_release_paths(served.clone());

        let satellite = start_local_satellite();
        let cli_bin = satellite.dir.0.join("base/bin").display().to_string();
        let destination = format!("{cli_bin}/tightbeam");
        let marker = satellite.dir.0.join("base/bin").join(BUILD_MARKER);
        let mut io = SatelliteIo {
            executable: gateway_cli.clone(),
            ssh_config: satellite.dir.0.join("ssh_config"),
            logs: Vec::new(),
            hosts: serde_json::json!([{ "name": "satellite", "ssh": "satellite", "cliBin": cli_bin }]),
        };
        let identity = Identity::User("e2e".to_owned());
        let old_cli = |io: &mut SatelliteIo| {
            let old = satellite.dir.0.join("base/bin/tightbeam");
            let _ = fs::remove_file(&old);
            let _ = fs::remove_file(&marker);
            fs::write(&old, "#!/bin/sh\n[ \"$1\" = version ] || exit 2\nprintf '0.1.8\\n'\n").unwrap();
            fs::set_permissions(&old, fs::Permissions::from_mode(0o755)).unwrap();
            io.logs.clear();
            requests.lock().unwrap().clear();
            remote_cli_snapshot(io, "satellite", &destination).unwrap()
        };
        let staged_leftovers = || {
            fs::read_dir(satellite.dir.0.join("base/bin"))
                .unwrap()
                .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
                .filter(|name| name.contains(".update-"))
                .collect::<Vec<_>>()
        };
        fs::write(satellite.dir.0.join("target"), "Linux aarch64\n").unwrap();

        // 1. Another target, and the downloaded archive is not the published one.
        let original = old_cli(&mut io);
        let mut fetcher = HttpReleaseAssetFetcher::at(base_url.clone());
        let error = update_clients_with_fetcher(&mut io, &identity, &mut fetcher).unwrap_err();
        assert!(error.contains("failed for 1 host"), "{error}");
        assert!(
            io.logs.iter().any(|line| line.starts_with("[update-clients] satellite: refused")
                && line.contains("release package SHA-256 mismatch")
                && line.contains(&package_name)),
            "{:?}",
            io.logs
        );
        assert_eq!(remote_cli_snapshot(&mut io, "satellite", &destination).unwrap(), original);
        assert!(!marker.exists(), "a refused update must not mark a build");
        assert_eq!(staged_leftovers(), Vec::<String>::new());
        assert_eq!(
            *requests.lock().unwrap(),
            vec![download("release-provenance.json"), download("SHA256SUMS"), download(&package_name)]
        );
        eprintln!("bad archive SHA-256 refused; satellite kept 0.1.8 {}", match &original {
            RemoteCliSnapshot::Present { sha256, .. } => sha256.as_str(),
            RemoteCliSnapshot::Missing => "missing",
        });

        // 2. Another target, with the published archive.
        *served.lock().unwrap() = release(archive.clone());
        old_cli(&mut io);
        let libexec = satellite.dir.0.join("base/libexec");
        let agent = libexec.join("harklight-agent");
        let _ = fs::remove_file(&agent);
        let mut from = "0.1.8";
        if bundled {
            // 2a. The companion cannot be installed: the promoted CLI is read
            // back, but no build marker is committed, so the next run retries.
            fs::create_dir_all(&libexec).unwrap();
            fs::set_permissions(&libexec, fs::Permissions::from_mode(0o555)).unwrap();
            let mut fetcher = HttpReleaseAssetFetcher::at(base_url.clone());
            let error = update_clients_with_fetcher(&mut io, &identity, &mut fetcher).unwrap_err();
            fs::set_permissions(&libexec, fs::Permissions::from_mode(0o755)).unwrap();
            assert!(error.contains("failed for 1 host"), "{error}");
            assert!(
                io.logs.iter().any(|line| line.starts_with("[update-clients] satellite: refused")),
                "{:?}",
                io.logs
            );
            assert_eq!(
                remote_cli_snapshot(&mut io, "satellite", &destination).unwrap(),
                RemoteCliSnapshot::Present {
                    version: version.to_owned(),
                    sha256: aarch64_sha.clone(),
                    build: None,
                }
            );
            assert!(!marker.exists(), "a failed companion must leave no build marker");
            assert!(!agent.exists());
            eprintln!("companion install failure: CLI promoted, no marker; retrying");
            io.logs.clear();
            requests.lock().unwrap().clear();
            from = version;
        }
        let mut fetcher = HttpReleaseAssetFetcher::at(base_url.clone());
        update_clients_with_fetcher(&mut io, &identity, &mut fetcher).unwrap();
        assert!(io.logs.iter().any(|line| line
            == &format!("[update-clients] selected {package_name} from {tag} for aarch64-unknown-linux-gnu")));
        assert!(io.logs.iter().any(|line| line
            == &format!("[update-clients] satellite: updated ({from} -> {version}) as {tag}")));
        assert_eq!(
            remote_cli_snapshot(&mut io, "satellite", &destination).unwrap(),
            RemoteCliSnapshot::Present {
                version: version.to_owned(),
                sha256: aarch64_sha.clone(),
                build: Some(2476),
            }
        );
        assert_eq!(fs::read_to_string(&marker).unwrap(), format!("{tag} {aarch64_sha}\n"));
        assert_eq!(staged_leftovers(), Vec::<String>::new());
        assert_eq!(
            *requests.lock().unwrap(),
            vec![download("release-provenance.json"), download("SHA256SUMS"), download(&package_name)]
        );
        if bundled {
            assert_eq!(fs::read(&agent).unwrap(), target_agent);
        }
        eprintln!("cross-target install: {package_name} sha256={aarch64_sha} build 2476 read back (bundled companion: {bundled})");

        // 3. The same target: this CLI is copied, and nothing is fetched.
        fs::remove_file(satellite.dir.0.join("target")).unwrap();
        old_cli(&mut io);
        let mut fetcher = HttpReleaseAssetFetcher::at(base_url.clone());
        update_clients_with_fetcher(&mut io, &identity, &mut fetcher).unwrap();
        assert!(io.logs.iter().any(|line| line
            == &format!("[update-clients] satellite: updated (0.1.8 -> {version}) as {tag}")));
        assert!(!io.logs.iter().any(|line| line.contains("selected")), "{:?}", io.logs);
        assert_eq!(
            remote_cli_snapshot(&mut io, "satellite", &destination).unwrap(),
            RemoteCliSnapshot::Present {
                version: version.to_owned(),
                sha256: gateway_sha.clone(),
                build: Some(2476),
            }
        );
        assert_eq!(fs::read_to_string(&marker).unwrap(), format!("{tag} {gateway_sha}\n"));
        if bundled {
            assert_eq!(fs::read(&agent).unwrap(), gateway_agent);
        }
        assert_eq!(*requests.lock().unwrap(), Vec::<String>::new());
        eprintln!("same-target copy: sha256={gateway_sha}, no release request");
    }
}
