use crate::process_tree::{Process, ProcessStartTime, Snapshot, read_process};
use std::collections::BTreeMap;
use std::time::Duration;

mod signal;
use signal::BoundProcess;

#[cfg(test)]
mod identity_tests;
#[cfg(test)]
mod launch_tests;
use std::fs;
use std::fs::OpenOptions;
use std::io;
use std::io::{Read, Write};
#[cfg(target_os = "macos")]
use std::os::darwin::fs::MetadataExt as DarwinMetadataExt;
use std::os::fd::AsRawFd;
#[cfg(target_os = "macos")]
use std::os::unix::fs::MetadataExt as UnixMetadataExt;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

const IDENTITY_AUTHORITY_VERSION: &str = "tightbeam-harness-identity-v2";
const IDENTITY_AUTHORITY_SUFFIX: &str = ".authority";
const TRACKED_GROUP_NO_SURVIVORS_STATUS: i32 = 4;

pub fn session_exec(args: &[String]) -> Result<i32, String> {
    session_exec_with_mode(args, 0o600, None)
}

pub fn cursor_session_exec(args: &[String]) -> Result<i32, String> {
    session_exec_with_mode(args, 0o640, Some("/usr/bin:/bin:/usr/sbin:/sbin"))
}

fn session_exec_with_mode(
    args: &[String],
    identity_mode: u32,
    fixed_path: Option<&str>,
) -> Result<i32, String> {
    let separator = args.iter().position(|arg| arg == "--").ok_or_else(|| {
        "usage: tightbeam harness-exec <identity-path> <launch-id> -- <command> [args...]"
            .to_string()
    })?;

    let (writer_lock, writer_receipt) = match separator {
        2 => (None, None),
        4 if fixed_path.is_none() && args[2] == "--writer-lock" => {
            (Some(Path::new(&args[3])), None)
        }
        6 if fixed_path.is_none()
            && args[2] == "--writer-lock"
            && args[4] == "--writer-receipt" =>
        {
            (Some(Path::new(&args[3])), Some(Path::new(&args[5])))
        }
        _ => return Err("invalid harness-exec options".into()),
    };

    if args.len() <= separator + 1 {
        return Err(
            "usage: tightbeam harness-exec <identity-path> <launch-id> -- <command> [args...]"
                .into(),
        );
    }

    let identity_path = Path::new(&args[0]);

    if let Some(parent) = identity_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|error| format!("harness identity directory could not be created: {error}"))?;
    }

    let mut identity = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(identity_mode)
        .open(identity_path)
        .map_err(|error| format!("harness identity could not be opened: {error}"))?;

    // CLOEXEC keeps this channel in the launcher, never in the executed harness.
    // Only a returned pre-publication error may authorize a terminal record.
    let (mut parent_report, mut child_report) = UnixStream::pair()
        .map_err(|error| format!("harness launch report channel failed: {error}"))?;
    let fork_result = if launch_step("fork").is_err() {
        -1
    } else {
        unsafe { libc::fork() }
    };
    match fork_result {
        -1 => {
            let error = format!(
                "harness session launcher could not fork: {}",
                io::Error::last_os_error()
            );
            write_terminal_failure(identity_path, &args[1], "fork", 1)?;
            return Err(error);
        }
        0 => {
            drop(parent_report);
        }
        child => {
            drop(child_report);
            let status = wait_for_session_child(child)?;
            let mut step = String::new();
            parent_report
                .read_to_string(&mut step)
                .map_err(|error| format!("harness launch report could not be read: {error}"))?;
            if let Some(step) = step.strip_suffix('\n').filter(|step| failure_step(step)) {
                write_terminal_failure(identity_path, &args[1], step, status)?;
            }
            return Ok(status);
        }
    }

    let writer_guard = match writer_lock.map(acquire_writer_lock).transpose() {
        Ok(lock) => lock,
        Err(error) => {
            let _ = writeln!(child_report, "writer_lock");
            return Err(error);
        }
    };
    if let Some(receipt) = writer_receipt {
        if receipt
            .with_extension("revoked")
            .try_exists()
            .unwrap_or(true)
        {
            let _ = writeln!(child_report, "writer_lock");
            return Err("account writer lease was revoked".into());
        }
    }
    if let Err((step, error)) = prepare_session_identity(identity_path, &mut identity, &args[1]) {
        // The parent publishes this only after waitpid. A crash before this write
        // leaves no proof and therefore cannot authorize recovery.
        let _ = writeln!(child_report, "{step}");
        return Err(error);
    }
    drop(child_report);

    let mut command = child_command(&args[separator + 1], &args[separator + 2..], fixed_path);
    command.env_remove("TIGHTBEAM_ACCOUNT_WRITER_FD");
    if let Some(receipt) = writer_receipt {
        use std::os::unix::process::ExitStatusExt;
        if let Some(lock) = &writer_guard {
            command.env("TIGHTBEAM_ACCOUNT_WRITER_FD", lock.as_raw_fd().to_string());
        }
        let status = command
            .status()
            .map_err(|error| format!("account writer could not be launched: {error}"))?;
        let code = status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or(0));
        publish_writer_receipt(receipt, &args[1], code)?;
        return Ok(code);
    }

    let error = command.exec();

    Err(format!("harness command could not be executed: {error}"))
}

pub fn revoke_writer(args: &[String]) -> Result<(), String> {
    let [lock, receipt] = args else {
        return Err("usage: tightbeam harness-writer-revoke <lock-path> <receipt-path>".into());
    };

    // A free lock alone is insufficient: an SSH command can still be on its
    // way to this host. Leave a marker under the lock before retiring its lease.
    let marker = Path::new(receipt).with_extension("revoked");
    let parent = marker
        .parent()
        .ok_or("account writer receipt has no directory")?;
    fs::create_dir_all(parent).map_err(|error| {
        format!("account writer receipt directory could not be created: {error}")
    })?;
    let _lock = acquire_writer_lock(Path::new(lock))?;
    (|| -> io::Result<()> {
        OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(&marker)?
            .sync_all()?;
        fs::File::open(parent)?.sync_all()
    })()
    .map_err(|error| format!("account writer revocation could not be persisted: {error}"))
}

fn publish_writer_receipt(path: &Path, lease: &str, code: i32) -> Result<(), String> {
    let temporary = path.with_extension("pending");
    let result = (|| -> io::Result<()> {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&temporary)?;
        writeln!(file, "tightbeam-account-writer-v1\t{lease}\t{code}")?;
        file.sync_all()?;
        fs::rename(&temporary, path)
    })();

    result.map_err(|error| format!("account writer receipt could not be published: {error}"))
}

fn acquire_writer_lock(path: &Path) -> Result<fs::File, String> {
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(path)
        .map_err(|error| format!("account writer lock could not be opened: {error}"))?;
    let fd = lock.as_raw_fd();

    if unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(format!(
            "account writer lock could not be acquired: {}",
            io::Error::last_os_error()
        ));
    }

    // The owning-host child keeps this descriptor through exec. The SSH
    // frontend never owns it, so losing that frontend cannot release it.
    if unsafe { libc::fcntl(fd, libc::F_SETFD, 0) } == -1 {
        return Err(format!(
            "account writer lock could not be inherited: {}",
            io::Error::last_os_error()
        ));
    }
    Ok(lock)
}

fn launch_step(_step: &'static str) -> Result<(), (&'static str, String)> {
    #[cfg(test)]
    if std::env::var("TB_TEST_LAUNCH_FAILURE").ok().as_deref() == Some(_step) {
        return Err((_step, format!("injected {_step} failure")));
    }
    Ok(())
}

fn failure_step(step: &str) -> bool {
    matches!(
        step,
        "fork" | "session" | "leader" | "boot" | "start_time" | "write" | "writer_lock"
    )
}

fn prepare_session_identity(
    path: &Path,
    identity: &mut fs::File,
    launch: &str,
) -> Result<(), (&'static str, String)> {
    launch_step("session")?;
    if unsafe { libc::setsid() } == -1 {
        return Err((
            "session",
            format!(
                "harness session could not be created: {}",
                io::Error::last_os_error()
            ),
        ));
    }
    let pid = unsafe { libc::getpid() };
    let pgid = unsafe { libc::getpgrp() };
    launch_step("leader")?;
    if pid != pgid {
        return Err((
            "leader",
            format!("harness session leader mismatch: pid {pid}, process group {pgid}"),
        ));
    }
    launch_step("boot")?;
    let boot = boot_identity().map_err(|error| ("boot", error))?;
    launch_step("start_time")?;
    let start = read_process_start_time(pid).map_err(|error| {
        (
            "start_time",
            format!("harness session leader start time could not be read: {error}"),
        )
    })?;
    launch_step("write")?;
    publish_session_identity(path, identity, pid, pgid, start, &boot, launch)
        .map_err(|error| ("write", error))
}

fn write_terminal_failure(
    path: &Path,
    launch: &str,
    step: &str,
    status: i32,
) -> Result<(), String> {
    let record = format!("tightbeam-launch-failed-v1\t{launch}\t{step}\t{status}\n");
    use std::os::unix::fs::PermissionsExt;
    let mut name = path.as_os_str().to_owned();
    name.push(".failed");
    let mode = fs::metadata(path)
        .map(|m| m.permissions().mode())
        .unwrap_or(0o600);
    atomic_record(&PathBuf::from(name), record.as_bytes(), mode)
        .map_err(|error| format!("harness terminal pre-identity record could not be written ({step}, exit {status}): {error}"))
}

fn atomic_record(path: &Path, bytes: &[u8], mode: u32) -> io::Result<()> {
    let mut pending_name = path.as_os_str().to_owned();
    pending_name.push(".pending");
    let pending = PathBuf::from(pending_name);
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(mode)
        .open(&pending)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(&pending, path)
}

/// Environment variables sudo exports into the target environment. The
/// dedicated Cursor identity is entered through sudo; the launcher has already
/// consumed SUDO_UID for its attestation, and the Cursor session plus its hook
/// subprocesses must not inherit these, or the launcher's unprivileged-invocation
/// test (rail guards) would misread a direct in-session call as a privilege
/// change. A new sudo by anyone else sets them afresh, so the sudoers-wildcard
/// confinement is unaffected.
const SUDO_ENV: [&str; 4] = ["SUDO_UID", "SUDO_GID", "SUDO_USER", "SUDO_COMMAND"];

/// The harness child: inherits the environment, except that a dedicated-identity
/// launch (`fixed_path`) pins PATH and scrubs sudo's exports.
fn child_command(program: &str, args: &[String], fixed_path: Option<&str>) -> Command {
    let mut command = Command::new(program);
    command.args(args);
    if let Some(path) = fixed_path {
        command.env("PATH", path);
        // The execution account's login shell is /usr/bin/false; never let a
        // SHELL inherited from sudo decide how Cursor runs its hooks.
        command.env("SHELL", "/bin/sh");
        for name in SUDO_ENV {
            command.env_remove(name);
        }
    }
    command
}

fn identity_authority_path(identity_path: &Path) -> PathBuf {
    let mut path = identity_path.as_os_str().to_owned();
    path.push(IDENTITY_AUTHORITY_SUFFIX);
    PathBuf::from(path)
}

fn publish_session_identity(
    identity_path: &Path,
    identity: &mut fs::File,
    pid: libc::pid_t,
    pgid: libc::pid_t,
    start_time: ProcessStartTime,
    boot_identity: &str,
    launch_id: &str,
) -> Result<(), String> {
    write_identity_authority(
        identity_path,
        pid,
        pgid,
        start_time,
        boot_identity,
        launch_id,
    )?;
    use std::os::unix::fs::PermissionsExt;
    let mode = identity
        .metadata()
        .map_err(|error| error.to_string())?
        .permissions()
        .mode();
    atomic_record(
        identity_path,
        format!("{pid}\t{pgid}\t{boot_identity}\t{launch_id}\n").as_bytes(),
        mode,
    )
    .map_err(|error| format!("harness identity could not be written: {error}"))
}

fn write_identity_authority(
    identity_path: &Path,
    pid: libc::pid_t,
    pgid: libc::pid_t,
    start_time: ProcessStartTime,
    boot_identity: &str,
    launch_id: &str,
) -> Result<(), String> {
    let path = identity_authority_path(identity_path);
    let mut authority = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .map_err(|error| format!("harness identity authority could not be opened: {error}"))?;
    writeln!(
        authority,
        "{IDENTITY_AUTHORITY_VERSION}\t{pid}\t{pgid}\t{}\t{}\t{boot_identity}\t{launch_id}",
        start_time.seconds, start_time.microseconds
    )
    .and_then(|_| authority.sync_all())
    .map_err(|error| format!("harness identity authority could not be written: {error}"))
}

fn wait_for_session_child(child: libc::pid_t) -> Result<i32, String> {
    let mut status = 0;

    loop {
        let waited = unsafe { libc::waitpid(child, &mut status, 0) };

        if waited == child {
            if libc::WIFEXITED(status) {
                return Ok(libc::WEXITSTATUS(status));
            }

            if libc::WIFSIGNALED(status) {
                return Ok(128 + libc::WTERMSIG(status));
            }

            return Err("harness session child ended without an exit status".into());
        }

        let error = std::io::Error::last_os_error();

        if error.kind() != std::io::ErrorKind::Interrupted {
            return Err(format!(
                "harness session child could not be waited: {error}"
            ));
        }
    }
}

pub fn print_boot_identity() -> Result<(), String> {
    println!("{}", boot_identity()?);
    Ok(())
}

pub fn group(args: &[String]) -> Result<i32, String> {
    if args
        .first()
        .is_some_and(|arg| arg == "--tracked-group-only")
    {
        return tracked_group_only(&args[1..]);
    }

    if args.len() != 4 && args.len() != 5 {
        return Err(
            "usage: tightbeam harness-group <process-group-id> <identity-path> <boot-identity> <launch-id> [authority-version]"
                .into(),
        );
    }

    if args
        .get(4)
        .is_some_and(|version| version != IDENTITY_AUTHORITY_VERSION)
    {
        return Err("harness authority protocol version is not supported".into());
    }

    let pgid: libc::pid_t = args[0]
        .parse::<i32>()
        .ok()
        .filter(|pgid| *pgid > 0)
        .ok_or_else(|| "process group id must be a positive integer".to_string())?;

    let target = HarnessTarget::load(pgid, &args[1], &args[2], &args[3])?;
    if target.revalidate_authority()? == HarnessAuthority::Gone {
        return Ok(0);
    }

    match freeze_harness_tree(&target)? {
        Some(sweep) => kill_harness_tree(&target, sweep),
        None => Ok(0),
    }
}

fn tracked_group_only(args: &[String]) -> Result<i32, String> {
    if args.len() != 4 && args.len() != 5 {
        return Err(
            "usage: tightbeam harness-group --tracked-group-only <process-group-id> <identity-path> <boot-identity> <launch-id> [authority-version]"
                .into(),
        );
    }

    if args
        .get(4)
        .is_some_and(|version| version != IDENTITY_AUTHORITY_VERSION)
    {
        return Err("harness authority protocol version is not supported".into());
    }

    let pgid: libc::pid_t = args[0]
        .parse::<i32>()
        .ok()
        .filter(|pgid| *pgid > 0)
        .ok_or_else(|| "process group id must be a positive integer".to_string())?;

    let target = HarnessTarget::load(pgid, &args[1], &args[2], &args[3])?;
    if !target.confirm_exited_group_survivors()? {
        // The caller keeps the original process-tree refusal when no recorded-group
        // members remain; an escaped helper alone does not select this cleanup path.
        return Ok(TRACKED_GROUP_NO_SURVIVORS_STATUS);
    }

    // A negative PGID signals only this group; detached helpers keep their own group.
    let result = unsafe { libc::kill(-pgid, libc::SIGKILL) };
    if result == 0 {
        return Ok(0);
    }

    let error = io::Error::last_os_error();
    if process_signal_target_gone(&error) {
        Ok(TRACKED_GROUP_NO_SURVIVORS_STATUS)
    } else {
        Err(format!(
            "process group {pgid} could not be signalled: {error}"
        ))
    }
}

/// Read-only use of the same identity and live-instance authority as signalling.
/// Exit 0 means absent; exit 3 means still live; errors never authorize settlement.
pub fn check_group(args: &[String]) -> Result<i32, String> {
    if args.len() != 4 && !(args.len() == 5 && args[4] == "recorded") {
        return Err(
            "usage: tightbeam harness-check <pgid> <identity-path> <boot-identity> <launch-id>"
                .into(),
        );
    }
    let pgid = args[0]
        .parse::<i32>()
        .ok()
        .filter(|pid| *pid > 0)
        .ok_or_else(|| "process group id must be a positive integer".to_string())?;
    if args.len() == 5 {
        read_identity_record(Path::new(&args[1]), pgid, &args[2], &args[3])?;
        return Ok(0);
    }
    let target = HarnessTarget::load(pgid, &args[1], &args[2], &args[3])?;
    Ok(match target.revalidate_authority()? {
        HarnessAuthority::Gone => 0,
        HarnessAuthority::Live => 3,
    })
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum HarnessAuthority {
    Live,
    Gone,
}

/// The authorized harness instance every signal in a sweep must still be killing.
struct HarnessTarget {
    pgid: libc::pid_t,
    identity_path: String,
    boot_identity: String,
    launch_id: String,
    leader_start_time: ProcessStartTime,
}

impl HarnessTarget {
    fn load(
        pgid: libc::pid_t,
        identity_path: &str,
        boot_identity: &str,
        launch_id: &str,
    ) -> Result<Self, String> {
        let leader_start_time =
            authorize_group_signal(Path::new(identity_path), pgid, boot_identity, launch_id)?;
        let target = Self {
            pgid,
            identity_path: identity_path.to_owned(),
            boot_identity: boot_identity.to_owned(),
            launch_id: launch_id.to_owned(),
            leader_start_time,
        };
        Ok(target)
    }

    /// Re-read boot identity, the identity file, and the live session leader before a signal.
    ///
    /// A pgid can be reused once the leader is gone; signalling the number alone is not enough
    /// to know the process group still belongs to this launch.
    fn revalidate_authority(&self) -> Result<HarnessAuthority, String> {
        self.revalidate_recorded_identity()?;
        verify_session_leader_instance(self.pgid, self.leader_start_time)
    }

    fn confirm_exited_group_survivors(&self) -> Result<bool, String> {
        // HarnessTarget::load authorized the launch identity. With its exact leader gone,
        // live members still carrying the recorded PGID are its surviving process group.
        self.confirm_leader_gone()?;

        let snapshot = Snapshot::capture()
            .map_err(|reason| format!("harness process table unreadable: {reason}"))?;
        let members = snapshot.group_members(self.pgid);

        Ok(members.iter().any(|member| !member.zombie))
    }

    fn revalidate_recorded_identity(&self) -> Result<(), String> {
        let recorded_start_time = authorize_group_signal(
            Path::new(&self.identity_path),
            self.pgid,
            &self.boot_identity,
            &self.launch_id,
        )?;
        if recorded_start_time != self.leader_start_time {
            Err("harness identity leader instance changed during cleanup".into())
        } else {
            Ok(())
        }
    }

    fn confirm_leader_gone(&self) -> Result<(), String> {
        self.confirm_leader_gone_with(read_process)
    }

    fn confirm_leader_gone_with(
        &self,
        read: impl FnOnce(libc::pid_t) -> io::Result<Process>,
    ) -> Result<(), String> {
        match read(self.pgid) {
            Ok(leader) if leader.start_time != self.leader_start_time => Err(format!(
                "process group {} no longer matches its session leader (pid reuse)",
                self.pgid
            )),
            Ok(leader) if leader.zombie => Ok(()),
            Ok(leader) if leader.pgid != self.pgid => Err(format!(
                "process group {} no longer matches its session leader (now in group {})",
                self.pgid, leader.pgid
            )),
            Ok(_) => Err(format!(
                "harness session leader {} is still live during credential cleanup",
                self.pgid
            )),
            Err(error) if process_read_target_gone(&error) => Ok(()),
            Err(error) => Err(format!(
                "harness session leader {} could not be verified: {error}",
                self.pgid
            )),
        }
    }

    fn require_live_before_signal(&self) -> Result<(), String> {
        match self.revalidate_authority()? {
            HarnessAuthority::Live => Ok(()),
            HarnessAuthority::Gone => Err(format!(
                "harness session leader {} disappeared during cleanup",
                self.pgid
            )),
        }
    }
}

/// The recorded session leader must still be the same process and lead `pgid`.
fn verify_session_leader_instance(
    pgid: libc::pid_t,
    expected_start_time: ProcessStartTime,
) -> Result<HarnessAuthority, String> {
    match read_process(pgid) {
        Ok(current) if current.start_time == expected_start_time => {
            if current.zombie {
                return leader_disappeared_authority(pgid);
            }
        }
        Ok(_) => {
            return Err(format!(
                "process group {pgid} no longer matches its session leader (pid/pgid reuse)"
            ));
        }
        Err(error) if process_read_target_gone(&error) => {
            return leader_disappeared_authority(pgid);
        }
        Err(error) => {
            return Err(format!(
                "harness session leader {pgid} start time could not be read: {error}"
            ));
        }
    }

    let actual_pgid = match read_process_group(pgid) {
        Ok(actual_pgid) => actual_pgid,
        Err(error) => {
            if error.raw_os_error() == Some(libc::ESRCH) {
                return leader_disappeared_authority(pgid);
            }
            return Err(format!(
                "harness session leader {pgid} process group could not be read: {error}"
            ));
        }
    };
    if actual_pgid != pgid {
        return Err(format!(
            "process group {pgid} no longer matches its session leader \
             (now in group {actual_pgid})"
        ));
    }

    Ok(HarnessAuthority::Live)
}

fn leader_disappeared_authority(pgid: libc::pid_t) -> Result<HarnessAuthority, String> {
    let snapshot = Snapshot::capture()
        .map_err(|reason| format!("harness session leader {pgid} disappeared; {reason}"))?;
    if snapshot
        .group_tree(pgid)
        .iter()
        .all(|pid| snapshot.process(*pid).is_some_and(|process| process.zombie))
    {
        Ok(HarnessAuthority::Gone)
    } else {
        Err(format!(
            "harness session leader {pgid} disappeared while process group still has members; group left unsignalled"
        ))
    }
}

/// One process the freeze proved was ours, bound to the start time read at capture.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct ProcessInstance {
    pid: libc::pid_t,
    pgid: libc::pid_t,
    start_time: ProcessStartTime,
}

fn read_process_start_time(pid: libc::pid_t) -> io::Result<ProcessStartTime> {
    read_process(pid).map(|process| process.start_time)
}

/// Field 22 of `/proc/<pid>/stat` after the closing paren — starttime in clock ticks.
#[cfg(test)]
fn parse_proc_starttime(stat: &[u8]) -> Option<u64> {
    crate::process_tree::parse_proc_stat(4242, std::str::from_utf8(stat).ok()?)
        .map(|process| process.start_time.seconds as u64)
}

/// The captured instance must still be the same process before a pid signal is sent.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ProcessAuthority {
    Live,
    Gone,
}

fn verify_process_instance(instance: &ProcessInstance) -> Result<ProcessAuthority, String> {
    match read_process_start_time(instance.pid) {
        Ok(current) if current == instance.start_time => {
            let actual_pgid = match read_process_group(instance.pid) {
                Ok(actual_pgid) => actual_pgid,
                Err(error) => {
                    if error.raw_os_error() == Some(libc::ESRCH) {
                        return Ok(ProcessAuthority::Gone);
                    }
                    return Err(format!(
                        "process {} process group could not be read: {error}",
                        instance.pid
                    ));
                }
            };
            if actual_pgid != instance.pgid {
                return Err(format!(
                    "process {} moved from group {} to {actual_pgid} (group reuse)",
                    instance.pid, instance.pgid
                ));
            }
            Ok(ProcessAuthority::Live)
        }
        Ok(_) => Err(format!(
            "process {} no longer matches its captured instance (pid reuse)",
            instance.pid
        )),
        Err(error) if process_read_target_gone(&error) => Ok(ProcessAuthority::Gone),
        Err(error) => Err(format!(
            "process {} start time could not be read: {error}",
            instance.pid
        )),
    }
}

/// Revisit the frozen tree until its membership stops growing. Every signal is delivered
/// through a retained process capability; group numbers are only discovery metadata.
const FREEZE_ROUNDS: usize = 8;

struct Sweep {
    leader: BoundProcess,
    frozen: BTreeMap<libc::pid_t, BoundProcess>,
    failures: Vec<String>,
    caller: libc::pid_t,
}

fn freeze_harness_tree(target: &HarnessTarget) -> Result<Option<Sweep>, String> {
    let Some(leader) = capture_sweep_leader(target)? else {
        return Ok(None);
    };
    let mut sweep = Sweep {
        leader,
        frozen: BTreeMap::new(),
        failures: Vec::new(),
        caller: unsafe { libc::getpid() },
    };
    match freeze_sweep_leader(target, &mut sweep)? {
        LeaderFreeze::Gone => return Ok(None),
        LeaderFreeze::Failed => return Ok(Some(sweep)),
        LeaderFreeze::Ready => {}
    }

    if freeze_tree_until_stable(target, &mut sweep)? {
        sweep
            .failures
            .push("harness tree freeze did not prove complete before kill".into());
    }
    Ok(Some(sweep))
}

fn freeze_tree_until_stable(target: &HarnessTarget, sweep: &mut Sweep) -> Result<bool, String> {
    for _ in 0..FREEZE_ROUNDS {
        if !freeze_tree_round(target, sweep)? {
            return Ok(false);
        }
    }
    Ok(true)
}

fn capture_sweep_leader(target: &HarnessTarget) -> Result<Option<BoundProcess>, String> {
    if target.revalidate_authority()? == HarnessAuthority::Gone {
        return Ok(None);
    }
    match BoundProcess::capture(ProcessInstance {
        pid: target.pgid,
        pgid: target.pgid,
        start_time: target.leader_start_time,
    })? {
        Some(leader) => Ok(Some(leader)),
        None if target.revalidate_authority()? == HarnessAuthority::Gone => Ok(None),
        None => Err(format!(
            "harness session leader {} disappeared before freeze",
            target.pgid
        )),
    }
}

enum LeaderFreeze {
    Gone,
    Failed,
    Ready,
}

fn freeze_sweep_leader(target: &HarnessTarget, sweep: &mut Sweep) -> Result<LeaderFreeze, String> {
    // Caller exclusion is decided before STOP. There is no group broadcast capable of
    // stopping the caller, even when it is the recorded leader or shares its group.
    if sweep.leader.instance.pid == sweep.caller {
        return Ok(LeaderFreeze::Ready);
    }
    if target.revalidate_authority()? == HarnessAuthority::Gone {
        return Ok(LeaderFreeze::Gone);
    }
    match sweep.leader.signal(libc::SIGSTOP)? {
        ProcessSignalResult::Gone => return record_gone_leader_freeze(target, sweep),
        ProcessSignalResult::Failed(error) => sweep.failures.push(format!(
            "process {} could not be stopped: {error}",
            target.pgid
        )),
        ProcessSignalResult::Delivered => {
            if matches!(wait_for_leader_freeze(target, sweep)?, LeaderFreeze::Gone) {
                return Ok(LeaderFreeze::Gone);
            }
        }
    }
    if sweep.failures.is_empty() {
        Ok(LeaderFreeze::Ready)
    } else {
        Ok(LeaderFreeze::Failed)
    }
}

fn record_gone_leader_freeze(
    target: &HarnessTarget,
    sweep: &mut Sweep,
) -> Result<LeaderFreeze, String> {
    if target.revalidate_authority()? == HarnessAuthority::Gone {
        Ok(LeaderFreeze::Gone)
    } else {
        sweep
            .failures
            .push("leader disappeared before freeze while its group remains".into());
        Ok(LeaderFreeze::Failed)
    }
}

fn wait_for_leader_freeze(
    target: &HarnessTarget,
    sweep: &mut Sweep,
) -> Result<LeaderFreeze, String> {
    match wait_for_stopped(&sweep.leader) {
        Ok(true) => {}
        Ok(false) if target.revalidate_authority()? == HarnessAuthority::Gone => {
            return Ok(LeaderFreeze::Gone);
        }
        Ok(false) => sweep
            .failures
            .push("leader exited before entering the frozen state".into()),
        Err(reason) => sweep.failures.push(reason),
    }
    Ok(LeaderFreeze::Ready)
}

fn freeze_tree_round(target: &HarnessTarget, sweep: &mut Sweep) -> Result<bool, String> {
    if let Err(reason) = require_sweep_authority(target, &sweep.leader) {
        sweep.failures.push(reason);
        return Ok(false);
    }
    let snapshot = match Snapshot::capture() {
        Ok(snapshot) => snapshot,
        Err(reason) => {
            sweep
                .failures
                .push(format!("harness process table unreadable: {reason}"));
            return Ok(false);
        }
    };
    let pending = pending_tree_members(target, sweep, &snapshot);
    capture_pending_members(target, sweep, &snapshot, pending)
}

fn pending_tree_members(
    target: &HarnessTarget,
    sweep: &mut Sweep,
    snapshot: &Snapshot,
) -> Vec<libc::pid_t> {
    let mut tree = snapshot.group_tree(target.pgid);
    // A captured escapee can have peers, children, and children reparented inside its
    // group. Extend the walk only while a captured member still proves that group.
    for process in sweep.frozen.values() {
        match verify_process_instance(&process.instance) {
            Ok(ProcessAuthority::Live) => tree.extend(snapshot.group_tree(process.instance.pgid)),
            Ok(ProcessAuthority::Gone) => {}
            Err(reason) => sweep.failures.push(reason),
        }
    }
    tree.into_iter()
        .filter(|pid| {
            *pid != sweep.caller && *pid != target.pgid && !sweep.frozen.contains_key(pid)
        })
        .collect()
}

fn capture_pending_members(
    target: &HarnessTarget,
    sweep: &mut Sweep,
    snapshot: &Snapshot,
    mut pending: Vec<libc::pid_t>,
) -> Result<bool, String> {
    let mut added = false;
    // Discover parent before child even when numeric PID order has wrapped. A whole
    // snapshot can contain many generations; FREEZE_ROUNDS does not limit tree depth.
    loop {
        let (remaining, advanced, captured) =
            capture_pending_pass(target, sweep, snapshot, pending);
        added |= captured;
        if remaining.is_empty() {
            return Ok(added);
        }
        if !advanced {
            sweep.failures.push(format!(
                "harness ancestry no longer provable for captured table entries {remaining:?}"
            ));
            return Ok(added);
        }
        pending = remaining;
    }
}

fn capture_pending_pass(
    target: &HarnessTarget,
    sweep: &mut Sweep,
    snapshot: &Snapshot,
    pending: Vec<libc::pid_t>,
) -> (Vec<libc::pid_t>, bool, bool) {
    let mut remaining = Vec::new();
    let mut advanced = false;
    let mut added = false;
    for pid in pending {
        let Some(observed) = snapshot.process(pid) else {
            continue;
        };
        if observed.zombie {
            continue;
        }
        let Some(anchor) = find_capture_anchor(sweep, observed) else {
            remaining.push(pid);
            continue;
        };
        let captured = capture_member(observed, anchor);
        advanced = true;
        if record_captured_member(target, sweep, observed.pid, captured) {
            added = true;
        }
    }
    (remaining, advanced, added)
}

fn find_capture_anchor<'a>(sweep: &'a Sweep, observed: &Process) -> Option<&'a BoundProcess> {
    std::iter::once(&sweep.leader)
        .chain(sweep.frozen.values())
        .find(|parent| {
            parent.instance.pid == observed.ppid || parent.instance.pgid == observed.pgid
        })
}

fn record_captured_member(
    target: &HarnessTarget,
    sweep: &mut Sweep,
    pid: libc::pid_t,
    captured: Result<Option<BoundProcess>, String>,
) -> bool {
    match captured {
        Ok(Some(process)) => {
            sweep.frozen.insert(pid, process);
            if let Err(reason) = stop_process(&sweep.frozen[&pid], target, &sweep.leader) {
                sweep.failures.push(reason);
            }
            true
        }
        Ok(None) => false,
        Err(reason) => {
            sweep.failures.push(reason);
            false
        }
    }
}

fn require_sweep_authority(target: &HarnessTarget, leader: &BoundProcess) -> Result<(), String> {
    target.require_live_before_signal()?;
    if !leader.alive()? {
        return Err(format!(
            "harness session leader {} disappeared during cleanup",
            target.pgid
        ));
    }
    Ok(())
}

fn capture_member(
    observed: &Process,
    anchor: &BoundProcess,
) -> Result<Option<BoundProcess>, String> {
    let require_anchor = || -> Result<(), String> {
        if !anchor.alive()? || verify_process_instance(&anchor.instance)? != ProcessAuthority::Live
        {
            return Err(format!(
                "process {} lost its captured ancestry/group anchor {}",
                observed.pid, anchor.instance.pid
            ));
        }
        Ok(())
    };
    require_anchor()?;
    let Some(process) = BoundProcess::capture(ProcessInstance {
        pid: observed.pid,
        pgid: observed.pgid,
        start_time: observed.start_time,
    })?
    else {
        return Ok(None);
    };
    let current = match read_process(observed.pid) {
        Ok(current) => current,
        Err(error) if process_read_target_gone(&error) => return Ok(None),
        Err(error) => {
            return Err(format!(
                "process {} ancestry unreadable: {error}",
                observed.pid
            ));
        }
    };
    if current.ppid != observed.ppid
        || current.pgid != observed.pgid
        || current.start_time != observed.start_time
    {
        return Err(format!(
            "process {} ancestry or instance changed during capture",
            observed.pid
        ));
    }
    require_anchor()?;
    Ok(Some(process))
}

fn stop_process(
    process: &BoundProcess,
    target: &HarnessTarget,
    leader: &BoundProcess,
) -> Result<(), String> {
    require_sweep_authority(target, leader)?;
    match process.signal(libc::SIGSTOP)? {
        ProcessSignalResult::Gone => return Ok(()),
        ProcessSignalResult::Failed(error) => {
            return Err(format!(
                "process {} could not be stopped: {error}",
                process.instance.pid
            ));
        }
        ProcessSignalResult::Delivered => {}
    }
    wait_for_stopped(process).map(|_| ())
}

fn wait_for_stopped(process: &BoundProcess) -> Result<bool, String> {
    wait_for_stopped_with(&process.instance, read_process)
}

fn wait_for_stopped_with(
    instance: &ProcessInstance,
    mut read: impl FnMut(libc::pid_t) -> io::Result<Process>,
) -> Result<bool, String> {
    loop {
        let current = match read(instance.pid) {
            Ok(current) => current,
            Err(error) if process_read_target_gone(&error) => return Ok(false),
            Err(error) => {
                return Err(format!(
                    "process {} stop state unreadable: {error}",
                    instance.pid
                ));
            }
        };
        // Linux can expose state X with detached PID links (and pgid -1) while reaping.
        // Finished processes no longer have a live instance to validate.
        if current.zombie {
            return Ok(false);
        }
        if current.start_time != instance.start_time || current.pgid != instance.pgid {
            return Err(format!(
                "process {} instance changed while awaiting STOP",
                instance.pid
            ));
        }
        if current.stopped {
            return Ok(true);
        }
        std::thread::sleep(Duration::from_millis(1));
    }
}

/// Captured escapees die first, then the recorded group's members, then its leader.
/// A missing leader during an established sweep is a failure for every captured survivor;
/// a later empty-group observation never erases that failure (PR30 F1).
fn kill_harness_tree(target: &HarnessTarget, mut sweep: Sweep) -> Result<i32, String> {
    for escaped in [true, false] {
        for process in sweep
            .frozen
            .values()
            .filter(|process| (process.instance.pgid != target.pgid) == escaped)
        {
            if let Err(reason) = kill_captured(process, target, &sweep.leader) {
                sweep.failures.push(reason);
            }
        }
    }
    if sweep.leader.instance.pid != sweep.caller {
        if let Err(reason) = kill_captured(&sweep.leader, target, &sweep.leader) {
            sweep.failures.push(reason);
        }
    }
    if sweep.failures.is_empty() {
        Ok(0)
    } else {
        Err(format!(
            "harness cleanup incomplete: {}",
            sweep.failures.join("; ")
        ))
    }
}

fn kill_captured(
    process: &BoundProcess,
    target: &HarnessTarget,
    leader: &BoundProcess,
) -> Result<(), String> {
    // Unlike pre-sweep empty-group success, losing the leader cannot settle a capture.
    require_sweep_authority(target, leader)?;
    match process.signal(libc::SIGKILL)? {
        ProcessSignalResult::Delivered | ProcessSignalResult::Gone => Ok(()),
        ProcessSignalResult::Failed(error) => Err(format!(
            "captured process {} outlived SIGKILL: {error}",
            process.instance.pid
        )),
    }
}

enum ProcessSignalResult {
    Delivered,
    Gone,
    Failed(io::Error),
}

#[cfg(test)]
fn signal_process_instance(
    instance: &ProcessInstance,
    signal: libc::c_int,
) -> Result<ProcessSignalResult, String> {
    match BoundProcess::capture(*instance)? {
        Some(process) => process.signal(signal),
        None => Ok(ProcessSignalResult::Gone),
    }
}

fn read_process_group(pid: libc::pid_t) -> io::Result<libc::pid_t> {
    #[cfg(test)]
    if let Some(errno) = PROCESS_GROUP_ERRNO.with(|value| value.take()) {
        return Err(io::Error::from_raw_os_error(errno));
    }
    let pgid = unsafe { libc::getpgid(pid) };
    if pgid == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(pgid)
    }
}

#[cfg(test)]
thread_local! {
    static PROCESS_SIGNAL_CALLS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    static PROCESS_GROUP_ERRNO: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) };
}

// Every captured member uses the stricter process errno classification on both
// platforms. Empty-group success is established by observation, never a member EPERM.
fn process_signal_target_gone(error: &io::Error) -> bool {
    error.raw_os_error() == Some(libc::ESRCH)
}

fn process_read_target_gone(error: &io::Error) -> bool {
    error.raw_os_error() == Some(libc::ESRCH) || error.kind() == io::ErrorKind::NotFound
}

// Preserve group-cleanup error coverage against the delivery predicate actually used
// by retained capabilities. Darwin's former numeric-killpg EPERM exception no longer
// applies; its empty-group success is covered by the real pre-sweep reap regression.
#[cfg(test)]
fn classify_group_kill(pgid: libc::pid_t, error: std::io::Error) -> Result<i32, String> {
    if process_signal_target_gone(&error) {
        Ok(0)
    } else {
        Err(format!(
            "process group {pgid} could not be signalled: {error}"
        ))
    }
}

#[cfg(all(test, target_os = "linux"))]
mod freeze_reap_tests {
    use super::*;
    use crate::process_tree::parse_proc_stat;

    #[test]
    fn freeze_wait_accepts_finished_processes_before_comparing_identity() {
        for state in ["X", "Z"] {
            let stat =
                format!("4242 (sleep) {state} 0 -1 -1 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 0 31415926");
            let current = parse_proc_stat(4242, &stat).unwrap();
            assert!(current.zombie);
            assert_eq!(current.pgid, -1);
            let instance = ProcessInstance {
                pid: current.pid,
                pgid: 4242,
                start_time: current.start_time,
            };
            assert_eq!(wait_for_stopped_with(&instance, |_| Ok(current)), Ok(false));
        }
    }

    #[test]
    fn leader_confirmation_accepts_reaping_but_rejects_reused_zombies() {
        for state in ["X", "Z"] {
            let current = parse_proc_stat(
                4242,
                &format!("4242 (sleep) {state} 0 -1 -1 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 0 31415926"),
            )
            .unwrap();
            assert!(current.zombie);
            assert_eq!(current.pgid, -1);
            let mut target = HarnessTarget {
                pgid: current.pid,
                identity_path: String::new(),
                boot_identity: String::new(),
                launch_id: String::new(),
                leader_start_time: current.start_time,
            };
            assert_eq!(target.confirm_leader_gone_with(|_| Ok(current)), Ok(()));
            target.leader_start_time.seconds += 1;
            let error = target
                .confirm_leader_gone_with(|_| Ok(current))
                .unwrap_err();
            assert_eq!(
                error,
                "process group 4242 no longer matches its session leader (pid reuse)"
            );
        }
    }

    #[test]
    fn freeze_wait_still_rejects_changed_live_instances() {
        let current = parse_proc_stat(
            4242,
            "4242 (sleep) T 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 0 31415926",
        )
        .unwrap();
        for change_start_time in [false, true] {
            let mut instance = ProcessInstance {
                pid: current.pid,
                pgid: current.pgid,
                start_time: current.start_time,
            };
            if change_start_time {
                instance.start_time.seconds += 1;
            } else {
                instance.pgid += 1;
            }
            let error = wait_for_stopped_with(&instance, |_| Ok(current)).unwrap_err();
            assert_eq!(error, "process 4242 instance changed while awaiting STOP");
        }
    }
}

#[cfg(test)]
mod group_kill_tests {
    use super::classify_group_kill;
    use std::io::Error;

    /// linux's answer for "nothing here to signal".
    #[test]
    fn esrch_is_already_gone_on_every_platform() {
        assert!(classify_group_kill(1234, Error::from_raw_os_error(libc::ESRCH)).is_ok());
    }

    /// darwin's answer for the same state. Read as a failure it aborted a live onboarding
    /// against a group `kill -0` reported as no such process.
    #[test]
    #[cfg(target_os = "macos")]
    fn eperm_is_refused_for_captured_group_members_on_darwin() {
        assert!(classify_group_kill(1234, Error::from_raw_os_error(libc::EPERM)).is_err());
    }

    /// On linux EPERM means somebody else's group, which must stay an error -- the darwin
    /// reading is not portable and must not leak across.
    #[test]
    #[cfg(target_os = "linux")]
    fn eperm_is_still_a_refusal_on_linux() {
        assert!(classify_group_kill(1234, Error::from_raw_os_error(libc::EPERM)).is_err());
    }

    /// Anything else is a real failure and must name itself.
    #[test]
    fn an_unexpected_errno_is_reported_with_the_group() {
        let error = classify_group_kill(4321, Error::from_raw_os_error(libc::EINVAL)).unwrap_err();
        assert!(error.contains("4321"), "{error}");
        assert!(error.contains("could not be signalled"), "{error}");
    }
}

#[cfg(test)]
mod signal_target_gone_tests {
    use super::process_signal_target_gone;
    use std::io::Error;

    #[test]
    fn esrch_means_gone_for_individual_process_signals() {
        assert!(process_signal_target_gone(&Error::from_raw_os_error(
            libc::ESRCH
        )));
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn eperm_is_not_gone_for_individual_process_signals_on_darwin() {
        assert!(!process_signal_target_gone(&Error::from_raw_os_error(
            libc::EPERM
        )));
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn eperm_is_not_gone_for_group_members_on_darwin() {
        assert!(!process_signal_target_gone(&Error::from_raw_os_error(
            libc::EPERM
        )));
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn eperm_is_not_gone_for_group_signals_on_linux() {
        assert!(!process_signal_target_gone(&Error::from_raw_os_error(
            libc::EPERM
        )));
    }
}

#[cfg(test)]
mod instance_authority_tests {
    use super::{
        HarnessTarget, PROCESS_GROUP_ERRNO, PROCESS_SIGNAL_CALLS, ProcessInstance,
        ProcessSignalResult, ProcessStartTime, boot_identity, freeze_harness_tree, group,
        parse_proc_starttime, read_process_start_time, signal_process_instance,
        verify_process_instance,
    };
    use std::fs;

    fn stale(time: ProcessStartTime) -> ProcessStartTime {
        ProcessStartTime {
            seconds: time.seconds.saturating_add(1),
            microseconds: time.microseconds,
        }
    }

    #[test]
    fn linux_starttime_is_read_from_proc_stat() {
        let stat = b"4242 (sleep) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 0 31415926";
        assert_eq!(parse_proc_starttime(stat), Some(31415926));
    }

    #[test]
    fn pgid_reuse_is_refused_when_a_captured_member_moved_groups() {
        let pid = unsafe { libc::getpid() };
        let actual_pgid = unsafe { libc::getpgid(pid) };
        assert_ne!(
            actual_pgid, -1,
            "live pid must have a readable process group"
        );
        let wrong_pgid = if actual_pgid != 1 { 1 } else { 2 };
        let start_time = read_process_start_time(pid).expect("live pid start time readable");
        let instance = ProcessInstance {
            pid,
            pgid: wrong_pgid,
            start_time,
        };
        let error = verify_process_instance(&instance).unwrap_err();
        assert!(
            error.contains("group reuse"),
            "expected group-reuse refusal, got: {error}"
        );
        assert!(
            !error.contains("pid reuse"),
            "must not pass via pid-reuse branch: {error}"
        );
    }

    #[test]
    fn signal_time_pid_reuse_never_reaches_numeric_kill() {
        PROCESS_SIGNAL_CALLS.with(|calls| calls.set(0));
        let pid = unsafe { libc::getpid() };
        let pgid = unsafe { libc::getpgid(pid) };
        let current = read_process_start_time(pid).expect("live pid start time readable");
        let reused = ProcessInstance {
            pid,
            pgid,
            start_time: stale(current),
        };

        let error = signal_process_instance(&reused, 0)
            .err()
            .expect("a pid now occupied by another instance must be refused");

        assert!(
            error.contains("pid reuse") || error.contains("captured process instance changed"),
            "expected an instance-reuse refusal, got: {error}"
        );
        PROCESS_SIGNAL_CALLS.with(|calls| assert_eq!(calls.get(), 0));
    }

    #[test]
    fn signal_time_esrch_never_reaches_numeric_kill() {
        PROCESS_SIGNAL_CALLS.with(|calls| calls.set(0));
        let pid = unsafe { libc::getpid() };
        let gone = ProcessInstance {
            pid,
            pgid: unsafe { libc::getpgid(pid) },
            start_time: read_process_start_time(pid).expect("live pid start time readable"),
        };
        PROCESS_GROUP_ERRNO.with(|errno| errno.set(Some(libc::ESRCH)));

        assert!(matches!(
            signal_process_instance(&gone, 0),
            Ok(ProcessSignalResult::Gone)
        ));
        PROCESS_SIGNAL_CALLS.with(|calls| assert_eq!(calls.get(), 0));
    }

    #[test]
    fn signal_time_pgid_reuse_never_reaches_numeric_killpg() {
        PROCESS_SIGNAL_CALLS.with(|calls| calls.set(0));
        // Our own pid, not getpgrp(). A process group OUTLIVES its leader, so
        // the runner's group leader may already have exited — reading its start
        // time is then ESRCH, and the refusal under test never runs because the
        // product routes a gone leader to `leader_disappeared_authority`
        // instead. What this test means is "a leader whose start time no longer
        // matches is refused as reuse", and that needs a leader guaranteed
        // alive. We are one. The other tests here already do this.
        let pgid = unsafe { libc::getpid() };
        let current = read_process_start_time(pgid).expect("own start time readable");
        let captured = stale(current);
        let boot = boot_identity().expect("boot identity readable");
        let launch = "signal-time-pgid-reuse";
        let path = std::env::temp_dir().join(format!(
            "tightbeam-pgid-reuse-{}-{}",
            std::process::id(),
            current.seconds
        ));
        fs::write(
            &path,
            format!(
                "{pgid}\t{pgid}\t{}\t{}\t{boot}\t{launch}\n",
                captured.seconds, captured.microseconds
            ),
        )
        .unwrap();
        let target = HarnessTarget {
            pgid,
            identity_path: path.to_string_lossy().into_owned(),
            boot_identity: boot,
            launch_id: launch.into(),
            leader_start_time: captured,
        };

        let error = freeze_harness_tree(&target)
            .err()
            .expect("a pgid now led by another instance must be refused");

        assert!(error.contains("pid/pgid reuse"), "{error}");
        PROCESS_SIGNAL_CALLS.with(|calls| assert_eq!(calls.get(), 0));
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn disappeared_leader_with_an_empty_group_never_reaches_numeric_killpg() {
        PROCESS_SIGNAL_CALLS.with(|calls| calls.set(0));
        let pgid = 999_999_123;
        let captured = ProcessStartTime {
            seconds: 1,
            microseconds: 0,
        };
        let boot = boot_identity().expect("boot identity readable");
        let launch = "disappeared-leader";
        let path = std::env::temp_dir().join(format!(
            "tightbeam-disappeared-leader-{}",
            std::process::id()
        ));
        fs::write(&path, format!("{pgid}\t{pgid}\t1\t0\t{boot}\t{launch}\n")).unwrap();
        let target = HarnessTarget {
            pgid,
            identity_path: path.to_string_lossy().into_owned(),
            boot_identity: boot,
            launch_id: launch.into(),
            leader_start_time: captured,
        };

        group(&[
            pgid.to_string(),
            target.identity_path.clone(),
            target.boot_identity.clone(),
            target.launch_id.clone(),
        ])
        .expect("an observed-empty group needs no signal delivery");

        PROCESS_SIGNAL_CALLS.with(|calls| assert_eq!(calls.get(), 0));
        fs::remove_file(path).unwrap();
    }
}

#[cfg(target_os = "linux")]
fn boot_identity() -> Result<String, String> {
    fs::read_to_string("/proc/sys/kernel/random/boot_id")
        .map(|value| value.trim().to_owned())
        .map_err(|error| format!("kernel boot identity unavailable: {error}"))
}

#[cfg(target_os = "macos")]
fn boot_identity() -> Result<String, String> {
    let metadata = fs::metadata("/var/run/com.apple.logind.didRunThisBoot")
        .map_err(|error| format!("boot marker unavailable: {error}"))?;
    Ok(format!(
        "logind-this-boot:{}:{}:{}",
        metadata.dev(),
        metadata.ino(),
        metadata.st_birthtime()
    ))
}

fn authorize_group_signal(
    path: &Path,
    pgid: libc::pid_t,
    expected_boot_identity: &str,
    launch_id: &str,
) -> Result<ProcessStartTime, String> {
    if boot_identity()? != expected_boot_identity {
        return Err("harness boot identity does not match the current boot".into());
    }

    read_identity_record(path, pgid, expected_boot_identity, launch_id)
}

fn read_identity_record(
    path: &Path,
    pgid: libc::pid_t,
    expected_boot_identity: &str,
    launch_id: &str,
) -> Result<ProcessStartTime, String> {
    let mut identity = OpenOptions::new()
        .read(true)
        .open(path)
        .map_err(|error| format!("harness identity could not be opened: {error}"))?;

    let mut recorded = String::new();
    identity
        .read_to_string(&mut recorded)
        .map_err(|error| format!("harness identity could not be read: {error}"))?;
    if !recorded.ends_with('\n') {
        return Err("harness identity publication is incomplete".into());
    }
    let fields = recorded.trim_end().split('\t').collect::<Vec<_>>();
    match fields.as_slice() {
        [pid, group, seconds, microseconds, boot, launch]
            if identity_matches(
                pid,
                group,
                boot,
                launch,
                pgid,
                expected_boot_identity,
                launch_id,
            ) =>
        {
            parse_start_time(seconds, microseconds)
        }
        [pid, group, boot, launch]
            if identity_matches(
                pid,
                group,
                boot,
                launch,
                pgid,
                expected_boot_identity,
                launch_id,
            ) =>
        {
            read_identity_authority(path, pgid, expected_boot_identity, launch_id)
        }
        _ => Err("harness identity does not match the requested process group".into()),
    }
}

fn identity_matches(
    pid: &str,
    group: &str,
    boot_identity: &str,
    launch: &str,
    pgid: libc::pid_t,
    expected_boot_identity: &str,
    launch_id: &str,
) -> bool {
    pid == pgid.to_string()
        && group == pgid.to_string()
        && boot_identity == expected_boot_identity
        && launch == launch_id
}

fn parse_start_time(seconds: &str, microseconds: &str) -> Result<ProcessStartTime, String> {
    parse_start_time_with_diagnostics(seconds, microseconds, &mut io::stderr())
}

fn parse_start_time_with_diagnostics(
    seconds: &str,
    microseconds: &str,
    stderr: &mut impl Write,
) -> Result<ProcessStartTime, String> {
    let mut invalid_component = |component, cause: std::num::ParseIntError| {
        let _ = writeln!(
            stderr,
            "harness identity: invalid leader start time {component} ({:?})",
            cause.kind()
        );
        "harness identity carries an invalid leader start time".to_owned()
    };
    let seconds = seconds
        .parse::<libc::time_t>()
        .map_err(|cause| invalid_component("seconds", cause))?;
    let microseconds = microseconds
        .parse::<i32>()
        .map_err(|cause| invalid_component("microseconds", cause))?;
    Ok(ProcessStartTime {
        seconds,
        microseconds,
    })
}

fn read_identity_authority(
    identity_path: &Path,
    pgid: libc::pid_t,
    expected_boot_identity: &str,
    launch_id: &str,
) -> Result<ProcessStartTime, String> {
    let path = identity_authority_path(identity_path);
    let mut authority = OpenOptions::new()
        .read(true)
        .open(&path)
        .map_err(|error| format!("harness identity authority could not be opened: {error}"))?;
    let mut recorded = String::new();
    authority
        .read_to_string(&mut recorded)
        .map_err(|error| format!("harness identity authority could not be read: {error}"))?;
    if !recorded.ends_with('\n') {
        return Err("harness identity publication is incomplete".into());
    }
    let fields = recorded.trim_end().split('\t').collect::<Vec<_>>();
    match fields.as_slice() {
        [version, pid, group, seconds, microseconds, boot, launch]
            if *version == IDENTITY_AUTHORITY_VERSION
                && identity_matches(
                    pid,
                    group,
                    boot,
                    launch,
                    pgid,
                    expected_boot_identity,
                    launch_id,
                ) =>
        {
            parse_start_time(seconds, microseconds)
        }
        _ => Err("harness identity authority does not match the requested process group".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_leader_start_time_preserves_refusal_and_reports_parse_category() {
        for (seconds, microseconds, component) in [
            ("private-seconds", "0", "seconds"),
            ("0", "private-microseconds", "microseconds"),
        ] {
            let mut warning = Vec::new();
            let result = parse_start_time_with_diagnostics(seconds, microseconds, &mut warning);
            assert_eq!(
                result,
                Err("harness identity carries an invalid leader start time".to_owned())
            );
            assert_eq!(
                String::from_utf8(warning).unwrap(),
                format!("harness identity: invalid leader start time {component} (InvalidDigit)\n")
            );
        }
    }
    use std::os::unix::fs::symlink;

    fn test_path(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "tightbeam-harness-process-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }

    #[test]
    fn group_rejects_non_positive_ids() {
        assert!(
            group(&[
                "0".into(),
                "identity".into(),
                "boot".into(),
                "launch".into()
            ])
            .is_err()
        );
        assert!(
            group(&[
                "-1".into(),
                "identity".into(),
                "boot".into(),
                "launch".into()
            ])
            .is_err()
        );
    }

    #[test]
    fn group_refuses_a_different_boot_before_signalling() {
        let pgid = unsafe { libc::getpgrp() };

        assert_eq!(
            group(&[
                pgid.to_string(),
                "/identity/path/that/does/not/exist".into(),
                "wrong-boot".into(),
                "wrong-launch".into()
            ]),
            Err("harness boot identity does not match the current boot".into())
        );

        assert_eq!(
            group(&[
                pgid.to_string(),
                "/identity/path/that/does/not/exist".into(),
                "wrong-boot".into(),
                "wrong-launch".into(),
                IDENTITY_AUTHORITY_VERSION.into(),
            ]),
            Err("harness boot identity does not match the current boot".into())
        );
    }

    #[test]
    fn group_refuses_an_unknown_authority_protocol_before_loading_identity() {
        let pgid = unsafe { libc::getpgrp() };

        assert_eq!(
            group(&[
                pgid.to_string(),
                "/identity/path/that/does/not/exist".into(),
                "wrong-boot".into(),
                "wrong-launch".into(),
                "tightbeam-harness-identity-unknown".into(),
            ]),
            Err("harness authority protocol version is not supported".into())
        );
    }

    #[test]
    fn session_exec_refuses_a_pre_existing_identity_file() {
        let path = test_path("existing");
        fs::write(&path, "existing identity").unwrap();

        let result = session_exec(&[
            path.to_string_lossy().into_owned(),
            "launch".into(),
            "--".into(),
            "unused".into(),
        ]);

        assert!(matches!(
            result,
            Err(ref reason) if reason.starts_with("harness identity could not be opened:")
        ));
        assert_eq!(fs::read_to_string(&path).unwrap(), "existing identity");
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn session_exec_refuses_an_identity_symlink() {
        let target = test_path("symlink-target");
        let path = test_path("symlink");
        fs::write(&target, "target identity").unwrap();
        symlink(&target, &path).unwrap();

        let result = session_exec(&[
            path.to_string_lossy().into_owned(),
            "launch".into(),
            "--".into(),
            "unused".into(),
        ]);

        assert!(matches!(
            result,
            Err(ref reason) if reason.starts_with("harness identity could not be opened:")
        ));
        assert_eq!(fs::read_to_string(&target).unwrap(), "target identity");
        fs::remove_file(path).unwrap();
        fs::remove_file(target).unwrap();
    }

    #[test]
    fn cursor_session_exec_replaces_the_inherited_path() {
        let identity = test_path("cursor-identity");
        let output = test_path("cursor-path");
        let script = format!("printf %s \"$PATH\" > {}", output.display());

        assert_eq!(
            cursor_session_exec(&[
                identity.to_string_lossy().into_owned(),
                "launch".into(),
                "--".into(),
                "/bin/sh".into(),
                "-c".into(),
                script,
            ]),
            Ok(0)
        );
        assert_eq!(
            fs::read_to_string(&output).unwrap(),
            "/usr/bin:/bin:/usr/sbin:/sbin"
        );
        fs::remove_file(identity).unwrap();
        fs::remove_file(output).unwrap();
    }

    #[test]
    fn dedicated_identity_child_pins_path_and_scrubs_sudo_exports() {
        use std::ffi::OsStr;
        let command = child_command(
            "/bin/sh",
            &["-c".to_owned(), "true".to_owned()],
            Some("/usr/bin:/bin"),
        );
        let envs: Vec<(&OsStr, Option<&OsStr>)> = command.get_envs().collect();
        assert!(envs.contains(&(OsStr::new("PATH"), Some(OsStr::new("/usr/bin:/bin")))));
        assert!(envs.contains(&(OsStr::new("SHELL"), Some(OsStr::new("/bin/sh")))));
        for name in SUDO_ENV {
            assert!(
                envs.contains(&(OsStr::new(name), None)),
                "{name} must be removed"
            );
        }

        // Shared (operator-identity) harnesses inherit everything untouched.
        let plain = child_command("/bin/sh", &[], None);
        assert_eq!(plain.get_envs().count(), 0);
    }

    #[test]
    fn session_identity_publish_is_legacy_compatible_and_versioned() {
        let path = test_path("compatible-identity");
        let launch = "compatible-launch";
        let mut identity = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&path)
            .unwrap();
        let pid = unsafe { libc::getpid() };
        let pgid = unsafe { libc::getpgrp() };
        let start_time = read_process_start_time(pid).unwrap();
        let boot = boot_identity().unwrap();

        publish_session_identity(&path, &mut identity, pid, pgid, start_time, &boot, launch)
            .unwrap();

        let body = fs::read_to_string(&path).unwrap();
        let fields = body.trim_end().split('\t').collect::<Vec<_>>();
        assert_eq!(fields.len(), 4, "old coordinators require four fields");
        assert_eq!(fields[0], pid.to_string());
        assert_eq!(fields[1], pgid.to_string());
        assert_eq!(fields[3], launch);

        let authority_path = identity_authority_path(&path);
        let authority = fs::read_to_string(&authority_path).unwrap();
        let authority_fields = authority.trim_end().split('\t').collect::<Vec<_>>();
        assert_eq!(authority_fields.len(), 7);
        assert_eq!(authority_fields[0], IDENTITY_AUTHORITY_VERSION);
        assert_eq!(authority_fields[1], fields[0]);
        assert_eq!(authority_fields[2], fields[1]);
        assert_eq!(authority_fields[5], fields[2]);
        assert_eq!(authority_fields[6], fields[3]);

        fs::remove_file(authority_path).unwrap();
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn four_field_identity_without_versioned_authority_refuses() {
        let path = test_path("legacy-without-authority");
        let pgid = unsafe { libc::getpgrp() };
        let boot = boot_identity().unwrap();
        let launch = "legacy-without-authority";
        fs::write(&path, format!("{pgid}\t{pgid}\t{boot}\t{launch}\n")).unwrap();

        let error = authorize_group_signal(&path, pgid, &boot, launch).unwrap_err();
        assert!(
            error.starts_with("harness identity authority could not be opened:"),
            "{error}"
        );

        fs::remove_file(path).unwrap();
    }

    #[test]
    fn historical_six_field_identity_still_authorizes() {
        let path = test_path("historical-six-field");
        // Our own pid, for the same reason as the pgid-reuse test above: the
        // runner's group leader can already be gone. `authorize_group_signal`
        // parses the recorded start time out of the identity FILE and never
        // reads a live process, so any readable start time serves — it only has
        // to round-trip.
        let pgid = unsafe { libc::getpid() };
        let start = read_process_start_time(pgid).unwrap();
        let boot = boot_identity().unwrap();
        let launch = "historical-six-field";
        fs::write(
            &path,
            format!(
                "{pgid}\t{pgid}\t{}\t{}\t{boot}\t{launch}\n",
                start.seconds, start.microseconds
            ),
        )
        .unwrap();

        assert_eq!(
            authorize_group_signal(&path, pgid, &boot, launch),
            Ok(start)
        );

        fs::remove_file(path).unwrap();
    }
}
