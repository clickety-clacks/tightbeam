use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs;
use std::io::{self, Read};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value};

const LINEAGE_KEY: &[u8] = b"TIGHTBEAM_LINEAGE=";
const MACOS_LSOF_PATH: &str = "/usr/sbin/lsof";
const CANONICAL_ENTRIES: [&str; 10] = [
    "adapters",
    "assets",
    "auth",
    "bin",
    "gateway.json",
    "homes",
    "identity",
    "staging",
    "state.db",
    "work",
];

/// `Failed` keeps what went wrong (spawn error, pipe read error, exit status), so a
/// note says why a command failed instead of only that it did.
#[derive(Debug, Clone, PartialEq, Eq)]
enum CommandFailure {
    Timeout,
    Failed(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ProcessStartTime {
    seconds: libc::time_t,
    microseconds: libc::suseconds_t,
}

trait ProbeIo {
    fn proc_pids(&self) -> io::Result<Vec<u32>>;
    fn proc_read(&self, pid: u32, name: &str) -> io::Result<Vec<u8>>;
    fn proc_read_link(&self, pid: u32, name: &str) -> io::Result<Vec<u8>>;
    fn path_metadata(&self, path: &Path) -> io::Result<()>;
    fn directory_names(&self, path: &Path) -> io::Result<Vec<OsString>>;
    fn process_start_time(&self, pid: u32) -> io::Result<ProcessStartTime>;
    fn command(
        &self,
        program: &str,
        args: &[OsString],
        deadline: Duration,
    ) -> Result<Vec<u8>, CommandFailure>;
}

struct SystemIo;

impl ProbeIo for SystemIo {
    fn proc_pids(&self) -> io::Result<Vec<u32>> {
        let mut pids = Vec::new();
        for entry in fs::read_dir("/proc")? {
            let entry = entry?;
            if let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() {
                pids.push(pid);
            }
        }
        pids.sort_unstable();
        Ok(pids)
    }

    fn proc_read(&self, pid: u32, name: &str) -> io::Result<Vec<u8>> {
        fs::read(PathBuf::from("/proc").join(pid.to_string()).join(name))
    }

    fn proc_read_link(&self, pid: u32, name: &str) -> io::Result<Vec<u8>> {
        fs::read_link(PathBuf::from("/proc").join(pid.to_string()).join(name))
            .map(|path| path.as_os_str().as_bytes().to_vec())
    }

    fn path_metadata(&self, path: &Path) -> io::Result<()> {
        fs::symlink_metadata(path).map(|_| ())
    }

    fn directory_names(&self, path: &Path) -> io::Result<Vec<OsString>> {
        fs::read_dir(path)?
            .map(|entry| entry.map(|entry| entry.file_name()))
            .collect()
    }

    fn process_start_time(&self, pid: u32) -> io::Result<ProcessStartTime> {
        darwin_process_start_time(pid)
    }

    fn command(
        &self,
        program: &str,
        args: &[OsString],
        deadline: Duration,
    ) -> Result<Vec<u8>, CommandFailure> {
        let mut command = Command::new(program);
        command.args(args);
        let mut child = command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| CommandFailure::Failed(format!("spawn: {error}")))?;
        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| CommandFailure::Failed("stdout pipe unavailable".to_owned()))?;
        let mut stderr = child
            .stderr
            .take()
            .ok_or_else(|| CommandFailure::Failed("stderr pipe unavailable".to_owned()))?;
        let stdout_reader = thread::spawn(move || {
            let mut bytes = Vec::new();
            stdout.read_to_end(&mut bytes).map(|_| bytes)
        });
        let stderr_reader = thread::spawn(move || {
            let mut bytes = Vec::new();
            stderr.read_to_end(&mut bytes).map(|_| ())
        });
        let started = Instant::now();
        loop {
            match child.try_wait() {
                Ok(Some(status)) => {
                    let output = stdout_reader
                        .join()
                        .map_err(|_| CommandFailure::Failed("stdout reader panicked".to_owned()))?
                        .map_err(|error| {
                            CommandFailure::Failed(format!("reading stdout: {error}"))
                        })?;
                    stderr_reader
                        .join()
                        .map_err(|_| CommandFailure::Failed("stderr reader panicked".to_owned()))?
                        .map_err(|error| {
                            CommandFailure::Failed(format!("reading stderr: {error}"))
                        })?;
                    return if status.success() {
                        Ok(output)
                    } else {
                        Err(CommandFailure::Failed(status.to_string()))
                    };
                }
                Ok(None) if started.elapsed() < deadline => {
                    thread::sleep(Duration::from_millis(5));
                }
                Ok(None) => {
                    report_cleanup_result(child.kill(), "kill subprocess");
                    report_cleanup_result(child.wait(), "reap subprocess");
                    report_reader_cleanup(stdout_reader.join(), "join stdout reader");
                    report_reader_cleanup(stderr_reader.join(), "join stderr reader");
                    return Err(CommandFailure::Timeout);
                }
                Err(error) => {
                    report_cleanup_result(child.kill(), "kill subprocess");
                    report_cleanup_result(child.wait(), "reap subprocess");
                    report_reader_cleanup(stdout_reader.join(), "join stdout reader");
                    report_reader_cleanup(stderr_reader.join(), "join stderr reader");
                    return Err(CommandFailure::Failed(format!("waiting: {error}")));
                }
            }
        }
    }
}

#[cfg(any(test, target_os = "macos"))]
#[derive(Debug)]
enum KinfoProcFailure {
    NoSizingRecord,
    TruncatedRead,
}

#[cfg(any(test, target_os = "macos"))]
impl std::fmt::Display for KinfoProcFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::NoSizingRecord => "KERN_PROC_PID sizing query returned no kinfo_proc",
            Self::TruncatedRead => "KERN_PROC_PID read returned truncated kinfo_proc",
        })
    }
}

#[cfg(any(test, target_os = "macos"))]
impl std::error::Error for KinfoProcFailure {}

#[cfg(target_os = "macos")]
fn darwin_process_start_time(pid: u32) -> io::Result<ProcessStartTime> {
    let pid = libc::c_int::try_from(pid)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "pid exceeds c_int"))?;
    let mut mib = [libc::CTL_KERN, libc::KERN_PROC, libc::KERN_PROC_PID, pid];
    let mut size = 0;
    // SAFETY: `mib` names one KERN_PROC_PID query, and a null output pointer asks
    // the kernel for the required kinfo_proc buffer size.
    if unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            mib.len() as libc::c_uint,
            std::ptr::null_mut(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    } == -1
    {
        return Err(io::Error::last_os_error());
    }
    if size < std::mem::size_of::<libc::timeval>() {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            KinfoProcFailure::NoSizingRecord,
        ));
    }

    let mut buffer = vec![0u8; size];
    let mut written = buffer.len();
    // SAFETY: `buffer` is writable for `written` bytes. The kernel writes one
    // kinfo_proc, whose first field is extern_proc.p_un.__p_starttime.
    if unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            mib.len() as libc::c_uint,
            buffer.as_mut_ptr().cast(),
            &mut written,
            std::ptr::null_mut(),
            0,
        )
    } == -1
    {
        return Err(io::Error::last_os_error());
    }
    if written < std::mem::size_of::<libc::timeval>() {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            KinfoProcFailure::TruncatedRead,
        ));
    }

    // SAFETY: the successful sysctl wrote at least one timeval. `read_unaligned`
    // avoids imposing Rust alignment on the byte buffer.
    let start = unsafe { buffer.as_ptr().cast::<libc::timeval>().read_unaligned() };
    Ok(ProcessStartTime {
        seconds: start.tv_sec,
        microseconds: start.tv_usec,
    })
}

#[cfg(not(target_os = "macos"))]
fn darwin_process_start_time(_pid: u32) -> io::Result<ProcessStartTime> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "KERN_PROC_PID is only available on macOS",
    ))
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct RawProcess {
    pid: u32,
    start_time: Option<ProcessStartTime>,
    ppid: Option<u32>,
    pgid: Option<u32>,
    token: Option<Vec<u8>>,
    evidence: &'static str,
    executable: Option<Vec<u8>>,
    cwd: Option<Vec<u8>>,
    elapsed_s: Option<u64>,
    harnesses: Vec<String>,
}

#[derive(Debug, Clone)]
struct RawFacts {
    platform: &'static str,
    pids_scanned: usize,
    pids_env_unreadable: Option<usize>,
    processes: Vec<RawProcess>,
    notes: Vec<String>,
    collection_failure: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Host {
    hostname: String,
    platform: &'static str,
    probe_version: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Entries {
    adapters: &'static str,
    assets: &'static str,
    auth: &'static str,
    bin: &'static str,
    gateway_json: &'static str,
    homes: &'static str,
    identity: &'static str,
    staging: &'static str,
    state_db: &'static str,
    work: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct BaseDir {
    path: String,
    status: &'static str,
    entries: Entries,
    adapter_stderr_log_count: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct CredentialHealth {
    kind: &'static str,
    status: &'static str,
    corrupt_fields: Vec<&'static str>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Candidate {
    pid: u32,
    ppid: Option<u32>,
    pgid: Option<u32>,
    lineage: Option<String>,
    lineage_raw: Option<String>,
    lineage_raw_b64: Option<String>,
    evidence: &'static str,
    executable: Option<String>,
    elapsed_s: Option<u64>,
    started_at_s: Option<u64>,
    cwd: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct AdapterCandidate {
    pid: u32,
    harness: String,
    ppid: Option<u32>,
    pgid: Option<u32>,
    lineage: Option<String>,
    lineage_raw: Option<String>,
    lineage_raw_b64: Option<String>,
    evidence: &'static str,
    executable: Option<String>,
    elapsed_s: Option<u64>,
    started_at_s: Option<u64>,
    cwd: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Epistemics {
    census_grade: &'static str,
    absence_means: &'static str,
    lineage_is_claim: bool,
    pids_scanned: usize,
    pids_env_unreadable: Option<usize>,
    platform_limits: Vec<&'static str>,
    notes: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Report {
    schema: &'static str,
    probed_at_ms: u64,
    collection_ms: u64,
    host: Host,
    base_dir: BaseDir,
    credential_health: BTreeMap<String, CredentialHealth>,
    marked_candidates: Vec<Candidate>,
    identity_candidates: BTreeMap<String, Vec<u32>>,
    adapter_candidates: Vec<AdapterCandidate>,
    epistemics: Epistemics,
}

#[derive(Debug, Clone)]
struct TokenFields {
    lineage: Option<String>,
    raw: Option<String>,
    raw_b64: Option<String>,
}

fn base64url_decode(input: &[u8]) -> Option<Vec<u8>> {
    let mut output = Vec::with_capacity(input.len() * 3 / 4);
    let mut accumulator = 0u32;
    let mut bits = 0u8;
    for byte in input {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'-' => 62,
            b'_' => 63,
            _ => return None,
        };
        accumulator = (accumulator << 6) | u32::from(value);
        bits += 6;
        while bits >= 8 {
            bits -= 8;
            output.push((accumulator >> bits) as u8);
            accumulator &= (1u32 << bits).saturating_sub(1);
        }
    }
    if bits == 6 || (bits > 0 && accumulator != 0) {
        None
    } else {
        Some(output)
    }
}

fn base64_standard(input: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut result = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let value = (u32::from(chunk[0]) << 16)
            | (u32::from(*chunk.get(1).unwrap_or(&0)) << 8)
            | u32::from(*chunk.get(2).unwrap_or(&0));
        result.push(ALPHABET[((value >> 18) & 63) as usize] as char);
        result.push(ALPHABET[((value >> 12) & 63) as usize] as char);
        result.push(if chunk.len() > 1 {
            ALPHABET[((value >> 6) & 63) as usize] as char
        } else {
            '='
        });
        result.push(if chunk.len() > 2 {
            ALPHABET[(value & 63) as usize] as char
        } else {
            '='
        });
    }
    result
}

fn token_fields(token: Option<&[u8]>) -> TokenFields {
    let Some(token) = token else {
        return TokenFields {
            lineage: None,
            raw: None,
            raw_b64: None,
        };
    };
    let bounded = &token[..token.len().min(256)];
    let raw = String::from_utf8_lossy(bounded);
    let raw_b64 = Some(base64_standard(bounded));
    let lineage = token
        .strip_prefix(b"tb1-")
        .and_then(base64url_decode)
        .and_then(|bytes| String::from_utf8(bytes).ok());
    TokenFields {
        lineage,
        raw: Some(raw.into_owned()),
        raw_b64,
    }
}

fn exact_environ_token(bytes: &[u8]) -> Option<Vec<u8>> {
    bytes
        .split(|byte| *byte == 0)
        .find_map(|entry| entry.strip_prefix(LINEAGE_KEY).map(ToOwned::to_owned))
}

fn adapter_harnesses(
    bytes: &[u8],
    catalog: Option<&crate::harnesses::HarnessCatalog>,
) -> Vec<String> {
    catalog
        .map(|catalog| {
            catalog
                .harnesses
                .iter()
                .filter(|harness| {
                    harness.process_markers.iter().any(|marker| {
                        let marker = marker.as_bytes();
                        bytes.windows(marker.len()).any(|window| window == marker)
                    })
                })
                .map(|harness| harness.wire_name.clone())
                .collect()
        })
        .unwrap_or_default()
}

fn parse_stat(bytes: &[u8]) -> Option<(u32, u32, u64)> {
    let close = bytes.iter().rposition(|byte| *byte == b')')?;
    let rest = bytes.get(close + 2..)?;
    let fields = rest
        .split(|byte| byte.is_ascii_whitespace())
        .filter(|field| !field.is_empty())
        .collect::<Vec<_>>();
    Some((
        std::str::from_utf8(fields.get(1)?).ok()?.parse().ok()?,
        std::str::from_utf8(fields.get(2)?).ok()?.parse().ok()?,
        std::str::from_utf8(fields.get(19)?).ok()?.parse().ok()?,
    ))
}

fn is_not_found(error: &io::Error) -> bool {
    error.kind() == io::ErrorKind::NotFound
}

fn report_cleanup_result<T>(result: io::Result<T>, operation: &str) {
    if let Err(error) = result {
        probe_warning(format_args!(
            "Probe cleanup could not {operation} ({})",
            describe_io_error(&error)
        ));
    }
}

fn report_reader_cleanup<T>(result: thread::Result<io::Result<T>>, operation: &str) {
    match result {
        Ok(result) => report_cleanup_result(result, operation),
        Err(_panic_payload) => probe_warning(format_args!(
            "Probe cleanup could not {operation} (panic): reader panicked"
        )),
    }
}

fn describe_io_error(error: &io::Error) -> String {
    let kind = error.kind();
    #[cfg(any(test, target_os = "macos"))]
    if let Some(cause) = error
        .get_ref()
        .and_then(|source| source.downcast_ref::<KinfoProcFailure>())
    {
        return format!("{kind:?}: {cause}");
    }
    let message = match error.raw_os_error() {
        Some(errno) => io::Error::from_raw_os_error(errno),
        None => io::Error::from(kind),
    };
    format!("{kind:?}: {message}")
}

fn probe_warning(message: std::fmt::Arguments<'_>) {
    use std::io::Write;
    drop(writeln!(io::stderr().lock(), "{message}"));
}

fn observe_proc_read<T>(
    result: io::Result<T>,
    operation: &'static str,
    failures: &mut BTreeMap<(&'static str, String), usize>,
) -> Option<T> {
    match result {
        Ok(value) => Some(value),
        Err(error) if is_not_found(&error) => None,
        Err(error) => {
            *failures
                .entry((operation, describe_io_error(&error)))
                .or_default() += 1;
            None
        }
    }
}

fn collect_linux(
    io: &impl ProbeIo,
    own_pid: u32,
    catalog: Option<&crate::harnesses::HarnessCatalog>,
) -> Result<RawFacts, String> {
    let pids = io.proc_pids().map_err(|error| {
        probe_warning(format_args!(
            "Process enumeration failed ({})",
            describe_io_error(&error)
        ));
        "probe: process enumeration failed".to_owned()
    })?;
    let pids_scanned = pids.len();
    let mut pids_env_unreadable = 0usize;
    let mut failures = BTreeMap::new();
    let mut processes = Vec::new();
    for pid in pids {
        if pid == own_pid {
            continue;
        }
        let first = match observe_proc_read(io.proc_read(pid, "stat"), "stat", &mut failures)
            .and_then(|bytes| parse_stat(&bytes))
        {
            Some(value) => value,
            None => continue,
        };
        let (token, evidence) = match io.proc_read(pid, "environ") {
            Ok(bytes) => {
                let token = exact_environ_token(&bytes);
                let evidence = if token.is_some() {
                    "environ_exact"
                } else {
                    "none_observed"
                };
                (token, evidence)
            }
            Err(error) if is_not_found(&error) => continue,
            Err(error) => {
                *failures
                    .entry(("environ", describe_io_error(&error)))
                    .or_default() += 1;
                pids_env_unreadable += 1;
                (None, "env_unreadable")
            }
        };
        let cmdline = match io.proc_read(pid, "cmdline") {
            Ok(bytes) => Some(bytes),
            Err(error) if is_not_found(&error) => continue,
            Err(error) => {
                *failures
                    .entry(("cmdline", describe_io_error(&error)))
                    .or_default() += 1;
                None
            }
        };
        let harnesses = cmdline
            .as_deref()
            .map(|bytes| adapter_harnesses(bytes, catalog))
            .unwrap_or_default();
        if token.is_none() && harnesses.is_empty() {
            continue;
        }
        let executable = observe_proc_read(io.proc_read_link(pid, "exe"), "exe", &mut failures);
        let cwd = observe_proc_read(io.proc_read_link(pid, "cwd"), "cwd", &mut failures);
        let stable = observe_proc_read(io.proc_read(pid, "stat"), "stat recheck", &mut failures)
            .and_then(|bytes| parse_stat(&bytes))
            .is_some_and(|(_, _, start)| start == first.2);
        if !stable {
            continue;
        }
        processes.push(RawProcess {
            pid,
            start_time: None,
            ppid: Some(first.0),
            pgid: Some(first.1),
            token,
            evidence,
            executable,
            cwd,
            elapsed_s: None,
            harnesses,
        });
    }
    Ok(RawFacts {
        platform: "linux",
        pids_scanned,
        pids_env_unreadable: Some(pids_env_unreadable),
        processes,
        notes: failures
            .into_iter()
            .map(|((operation, reason), count)| {
                format!("proc {operation} read failed ({reason}), count={count}")
            })
            .collect(),
        collection_failure: None,
    })
}

fn bounded_tokens(line: &[u8]) -> Vec<Vec<u8>> {
    let mut tokens = Vec::new();
    let mut offset = 0usize;
    while let Some(found) = line[offset..]
        .windows(LINEAGE_KEY.len())
        .position(|window| window == LINEAGE_KEY)
    {
        let start = offset + found;
        let bounded = start == 0 || line[start - 1].is_ascii_whitespace();
        let value_start = start + LINEAGE_KEY.len();
        let end = line[value_start..]
            .iter()
            .position(|byte| byte.is_ascii_whitespace())
            .map_or(line.len(), |length| value_start + length);
        if bounded {
            tokens.push(line[value_start..end].to_vec());
        }
        offset = value_start.max(start + 1);
    }
    tokens
}

fn preferred_token(line: &[u8]) -> Option<Vec<u8>> {
    let tokens = bounded_tokens(line);
    tokens
        .iter()
        .find(|token| token_fields(Some(token)).lineage.is_some())
        .cloned()
        .or_else(|| tokens.into_iter().next())
}

fn parse_darwin_pass1(
    bytes: &[u8],
    own_pid: u32,
    catalog: Option<&crate::harnesses::HarnessCatalog>,
) -> (Vec<RawProcess>, usize) {
    let mut processes = Vec::new();
    let mut unparseable_rows = 0;
    for line in bytes.split(|byte| *byte == b'\n') {
        if line.iter().all(|byte| byte.is_ascii_whitespace()) {
            continue;
        }
        let Some((pid, command)) = parse_pid_command_line(line) else {
            unparseable_rows += 1;
            continue;
        };
        if pid == own_pid {
            continue;
        }
        let token = preferred_token(command);
        let harnesses = adapter_harnesses(command, catalog);
        if token.is_none() && harnesses.is_empty() {
            continue;
        }
        let evidence = if token.is_some() {
            "argv_or_env_indistinguishable"
        } else {
            "none_observed"
        };
        processes.push(RawProcess {
            pid,
            start_time: None,
            ppid: None,
            pgid: None,
            token,
            evidence,
            executable: None,
            cwd: None,
            elapsed_s: None,
            harnesses,
        });
    }
    (processes, unparseable_rows)
}

fn parse_pid_command_line(line: &[u8]) -> Option<(u32, &[u8])> {
    let mut cursor = 0usize;
    while line.get(cursor).is_some_and(u8::is_ascii_whitespace) {
        cursor += 1;
    }
    let pid_start = cursor;
    while line
        .get(cursor)
        .is_some_and(|byte| !byte.is_ascii_whitespace())
    {
        cursor += 1;
    }
    let pid = std::str::from_utf8(&line[pid_start..cursor])
        .ok()?
        .parse::<u32>()
        .ok()?;
    while line.get(cursor).is_some_and(u8::is_ascii_whitespace) {
        cursor += 1;
    }
    Some((pid, &line[cursor..]))
}

fn pid_list(processes: &[RawProcess]) -> OsString {
    processes
        .iter()
        .map(|process| process.pid.to_string())
        .collect::<Vec<_>>()
        .join(",")
        .into()
}

fn parse_pass2(bytes: &[u8]) -> (BTreeMap<u32, (u32, u32, Vec<u8>)>, usize) {
    let mut result = BTreeMap::new();
    let mut malformed = 0;
    for line in bytes.split(|byte| *byte == b'\n') {
        let mut cursor = 0usize;
        let mut fields = Vec::new();
        for _ in 0..3 {
            while line.get(cursor).is_some_and(u8::is_ascii_whitespace) {
                cursor += 1;
            }
            let start = cursor;
            while line
                .get(cursor)
                .is_some_and(|byte| !byte.is_ascii_whitespace())
            {
                cursor += 1;
            }
            if start == cursor {
                break;
            }
            fields.push(&line[start..cursor]);
        }
        while line.get(cursor).is_some_and(u8::is_ascii_whitespace) {
            cursor += 1;
        }
        let [pid, ppid, pgid] = fields.as_slice() else {
            if !fields.is_empty() {
                malformed += 1;
            }
            continue;
        };
        let comm = &line[cursor..];
        let parse = |value: &[u8]| std::str::from_utf8(value).ok()?.parse::<u32>().ok();
        if let (Some(pid), Some(ppid), Some(pgid)) = (parse(pid), parse(ppid), parse(pgid)) {
            result.insert(pid, (ppid, pgid, comm.to_vec()));
        } else {
            malformed += 1;
        }
    }
    (result, malformed)
}

fn parse_lsof(bytes: &[u8]) -> (BTreeMap<u32, Vec<u8>>, usize) {
    let mut result = BTreeMap::new();
    let mut malformed = 0;
    let mut pid = None;
    for line in bytes.split(|byte| *byte == b'\n') {
        if let Some(value) = line.strip_prefix(b"p") {
            pid = std::str::from_utf8(value)
                .ok()
                .and_then(|value| value.parse::<u32>().ok());
            if pid.is_none() {
                malformed += 1;
            }
        } else if let (Some(pid), Some(path)) = (pid, line.strip_prefix(b"n")) {
            result.insert(pid, path.to_vec());
        }
    }
    (result, malformed)
}

fn parse_etime(value: &[u8]) -> Option<u64> {
    let value = std::str::from_utf8(value).ok()?;
    let (days, clock) = value.split_once('-').map_or((0, value), |(days, rest)| {
        if days.is_empty() || days.len() > 5 {
            return (u64::MAX, rest);
        }
        (days.parse().unwrap_or(u64::MAX), rest)
    });
    if days == u64::MAX {
        return None;
    }
    let parts = clock
        .split(':')
        .map(str::parse::<u64>)
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    let (hours, minutes, seconds) = match parts.as_slice() {
        [minutes, seconds] => (0, *minutes, *seconds),
        [hours, minutes, seconds] => (*hours, *minutes, *seconds),
        _ => return None,
    };
    if hours > 23 || minutes > 59 || seconds > 59 {
        return None;
    }
    days.checked_mul(86_400)?
        .checked_add(hours.checked_mul(3_600)?)?
        .checked_add(minutes.checked_mul(60)?)?
        .checked_add(seconds)
}

fn parse_etime_output(bytes: &[u8]) -> (BTreeMap<u32, u64>, usize) {
    let mut result = BTreeMap::new();
    let mut malformed = 0;
    for line in bytes.split(|byte| *byte == b'\n') {
        let mut fields = line
            .split(|byte| byte.is_ascii_whitespace())
            .filter(|field| !field.is_empty());
        if let (Some(pid), Some(etime)) = (fields.next(), fields.next())
            && let (Some(pid), Some(elapsed)) = (
                std::str::from_utf8(pid)
                    .ok()
                    .and_then(|value| value.parse::<u32>().ok()),
                parse_etime(etime),
            )
        {
            result.insert(pid, elapsed);
        } else if !line.iter().all(u8::is_ascii_whitespace) {
            malformed += 1;
        }
    }
    (result, malformed)
}

fn note_failure(notes: &mut Vec<String>, command: &str, failure: CommandFailure) {
    notes.push(format!("{command} {}", failure_suffix(&failure)));
}

fn failure_suffix(failure: &CommandFailure) -> String {
    match failure {
        CommandFailure::Timeout => "timed out".to_owned(),
        CommandFailure::Failed(detail) => format!("failed ({detail})"),
    }
}

fn note_unparseable_rows(notes: &mut Vec<String>, command: &str, count: usize) {
    if count > 0 {
        let suffix = if count == 1 { "row" } else { "rows" };
        notes.push(format!("{command} contained {count} unparseable {suffix}"));
    }
}

fn note_identity_failure(notes: &mut Vec<String>, pid: u32, error: &io::Error) {
    notes.push(format!(
        "sysctl identity failed for pid {pid} ({})",
        describe_io_error(error)
    ));
}

fn darwin_enumeration_error(failure: &CommandFailure) -> String {
    format!("probe: ps enumeration {}", failure_suffix(failure))
}

/// The facts doctor reports when the first macOS process enumeration produced no list.
fn darwin_enumeration_failed_facts(failure: &CommandFailure) -> RawFacts {
    let failure = darwin_enumeration_error(failure);
    RawFacts {
        platform: "macos",
        pids_scanned: 0,
        pids_env_unreadable: None,
        processes: Vec::new(),
        notes: vec![failure.clone()],
        collection_failure: Some(failure),
    }
}

fn collect_darwin(
    io: &impl ProbeIo,
    own_pid: u32,
    catalog: Option<&crate::harnesses::HarnessCatalog>,
) -> Result<RawFacts, CommandFailure> {
    let pass1 = io.command(
        "ps",
        &["-axEww".into(), "-o".into(), "pid=,command=".into()],
        Duration::from_millis(1500),
    )?;
    let pids_scanned = pass1
        .split(|byte| *byte == b'\n')
        .filter(|line| !line.iter().all(|byte| byte.is_ascii_whitespace()))
        .count();
    let mut notes = Vec::new();
    let mut collection_failure = None;
    let (mut processes, unparseable_rows) = parse_darwin_pass1(&pass1, own_pid, catalog);
    note_unparseable_rows(&mut notes, "ps enumeration", unparseable_rows);
    for process in &mut processes {
        match io.process_start_time(process.pid) {
            Ok(start_time) => process.start_time = Some(start_time),
            Err(error) => note_identity_failure(&mut notes, process.pid, &error),
        }
    }
    if !processes.is_empty() {
        let list = pid_list(&processes);
        match io.command(
            "ps",
            &[
                "-o".into(),
                "pid=,ppid=,pgid=,comm=".into(),
                "-p".into(),
                list.clone(),
            ],
            Duration::from_millis(1000),
        ) {
            Ok(bytes) => {
                let (details, malformed) = parse_pass2(&bytes);
                note_unparseable_rows(&mut notes, "ps process details", malformed);
                processes.retain_mut(|process| {
                    if let Some((ppid, pgid, executable)) = details.get(&process.pid) {
                        process.ppid = Some(*ppid);
                        process.pgid = Some(*pgid);
                        process.executable = Some(executable.clone());
                        true
                    } else {
                        false
                    }
                });
            }
            Err(failure) => note_failure(&mut notes, "ps pass 2", failure),
        }
        match io.command(
            MACOS_LSOF_PATH,
            &[
                "-n".into(),
                "-a".into(),
                "-p".into(),
                list,
                "-d".into(),
                "cwd".into(),
                "-Fn".into(),
            ],
            Duration::from_millis(1000),
        ) {
            Ok(bytes) => {
                let (cwd, malformed) = parse_lsof(&bytes);
                note_unparseable_rows(&mut notes, "lsof cwd", malformed);
                for process in &mut processes {
                    process.cwd = cwd.get(&process.pid).cloned();
                }
            }
            Err(failure) => {
                let failure = format!("probe: {MACOS_LSOF_PATH} {}", failure_suffix(&failure));
                notes.push(failure.clone());
                collection_failure = Some(failure);
            }
        }
    }
    Ok(RawFacts {
        platform: "macos",
        pids_scanned,
        pids_env_unreadable: None,
        processes,
        notes,
        collection_failure,
    })
}

fn add_elapsed(io: &impl ProbeIo, raw: &mut RawFacts) {
    if raw.processes.is_empty() {
        return;
    }
    match io.command(
        "ps",
        &[
            "-o".into(),
            "pid=,etime=".into(),
            "-p".into(),
            pid_list(&raw.processes),
        ],
        Duration::from_millis(1000),
    ) {
        Ok(bytes) => {
            let (elapsed, malformed) = parse_etime_output(&bytes);
            note_unparseable_rows(&mut raw.notes, "ps etime", malformed);
            for process in &mut raw.processes {
                process.elapsed_s = elapsed.get(&process.pid).copied();
            }
        }
        Err(failure) => note_failure(&mut raw.notes, "ps etime", failure),
    }
    if raw.platform == "macos" {
        raw.processes
            .retain(|process| match io.process_start_time(process.pid) {
                Ok(start_time) => process
                    .start_time
                    .is_none_or(|initial| initial == start_time),
                Err(error) => {
                    note_identity_failure(&mut raw.notes, process.pid, &error);
                    true
                }
            });
    }
}

fn hostname(io: &impl ProbeIo, notes: &mut Vec<String>) -> String {
    match io.command("uname", &["-n".into()], Duration::from_millis(1000)) {
        Ok(bytes) => String::from_utf8_lossy(&bytes).trim().to_owned(),
        Err(failure) => {
            note_failure(notes, "uname", failure);
            "(unknown)".to_owned()
        }
    }
}

fn status_for(
    io: &impl ProbeIo,
    path: &Path,
    label: &str,
    notes: &mut Vec<String>,
) -> &'static str {
    match io.path_metadata(path) {
        Ok(_) => "present",
        Err(error) if error.kind() == io::ErrorKind::NotFound => "absent",
        Err(error) => {
            notes.push(format!(
                "{label} metadata failed ({})",
                describe_io_error(&error)
            ));
            "unreadable"
        }
    }
}

fn entries_with(status: &'static str) -> Entries {
    Entries {
        adapters: status,
        assets: status,
        auth: status,
        bin: status,
        gateway_json: status,
        homes: status,
        identity: status,
        staging: status,
        state_db: status,
        work: status,
    }
}

fn inspect_base_dir(io: &impl ProbeIo, path: &Path, notes: &mut Vec<String>) -> BaseDir {
    let path_string = path.as_os_str().to_string_lossy().into_owned();
    let metadata_status = status_for(io, path, "base directory", notes);
    if metadata_status != "present" {
        return BaseDir {
            path: path_string,
            status: metadata_status,
            entries: entries_with(metadata_status),
            adapter_stderr_log_count: None,
        };
    }
    let names = match io.directory_names(path) {
        Ok(names) => names,
        Err(error) => {
            notes.push(format!(
                "base directory read_dir failed ({})",
                describe_io_error(&error)
            ));
            return BaseDir {
                path: path_string,
                status: "unreadable",
                entries: entries_with("unreadable"),
                adapter_stderr_log_count: None,
            };
        }
    };
    let mut value = |name: &str| status_for(io, &path.join(name), name, notes);
    let entries = Entries {
        adapters: value(CANONICAL_ENTRIES[0]),
        assets: value(CANONICAL_ENTRIES[1]),
        auth: value(CANONICAL_ENTRIES[2]),
        bin: value(CANONICAL_ENTRIES[3]),
        gateway_json: value(CANONICAL_ENTRIES[4]),
        homes: value(CANONICAL_ENTRIES[5]),
        identity: value(CANONICAL_ENTRIES[6]),
        staging: value(CANONICAL_ENTRIES[7]),
        state_db: value(CANONICAL_ENTRIES[8]),
        work: value(CANONICAL_ENTRIES[9]),
    };
    let count = names
        .iter()
        .filter(|name| {
            let bytes = name.as_bytes();
            bytes.starts_with(b"adapter-") && bytes.ends_with(b".stderr.log")
        })
        .count();
    BaseDir {
        path: path_string,
        status: "present",
        entries,
        adapter_stderr_log_count: Some(count),
    }
}

fn inspect_credential_health(base_dir: &Path) -> BTreeMap<String, CredentialHealth> {
    BTreeMap::from([("anthropic".to_owned(), inspect_anthropic_oauth(base_dir))])
}

fn inspect_anthropic_oauth(base_dir: &Path) -> CredentialHealth {
    let metadata_path = base_dir
        .join("auth")
        .join("claude")
        .join(".tightbeam")
        .join("credential.json");
    let metadata = match fs::read(&metadata_path) {
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Ok(Value::Object(metadata)) => metadata,
            Ok(_) => {
                probe_warning(format_args!(
                    "credential metadata invalid (shape): expected a JSON object"
                ));
                return credential_health("unverifiable", Vec::new());
            }
            Err(error) => {
                probe_warning(format_args!(
                    "credential metadata decode failed ({:?}): invalid JSON at line {}, column {}",
                    error.classify(),
                    error.line(),
                    error.column()
                ));
                return credential_health("unverifiable", Vec::new());
            }
        },
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            return credential_health("not_banked", Vec::new());
        }
        Err(error) => {
            probe_warning(format_args!(
                "credential metadata read failed ({})",
                describe_io_error(&error)
            ));
            return credential_health("unverifiable", Vec::new());
        }
    };

    if metadata.get("onboarded") != Some(&Value::Bool(true)) {
        return credential_health("not_banked", Vec::new());
    }
    // The recorded kind is authoritative. Metadata predating the kind field is a
    // subscription by construction, matching Credentials.kind_at/2; an API key is a bare
    // secret in this same file and must never be parsed as OAuth by shape.
    if metadata.get("kind").and_then(Value::as_str) == Some("api_key") {
        return credential_health("not_oauth", Vec::new());
    }

    let credential_path = base_dir
        .join("auth")
        .join("claude")
        .join(".credentials.json");
    let credential = match fs::read(&credential_path) {
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Ok(Value::Object(credential)) => credential,
            Ok(_) => {
                probe_warning(format_args!(
                    "OAuth credential invalid (shape): expected a JSON object"
                ));
                return credential_health("unverifiable", Vec::new());
            }
            Err(error) => {
                probe_warning(format_args!(
                    "OAuth credential decode failed ({:?}): invalid JSON at line {}, column {}",
                    error.classify(),
                    error.line(),
                    error.column()
                ));
                return credential_health("unverifiable", Vec::new());
            }
        },
        Err(error) => {
            probe_warning(format_args!(
                "OAuth credential read failed ({})",
                describe_io_error(&error)
            ));
            return credential_health("unverifiable", Vec::new());
        }
    };
    let Some(Value::Object(oauth)) = credential.get("claudeAiOauth") else {
        return credential_health("unverifiable", Vec::new());
    };

    // Mechanical projection of the authoritative Elixir refuse_hollow! rule. Only field
    // names survive this function; token bytes never enter the report or an error string.
    let mut fields = Vec::new();
    if blank_oauth_token(oauth.get("accessToken")) {
        fields.push("claudeAiOauth.accessToken");
    }
    if oauth.contains_key("refreshToken") && blank_oauth_token(oauth.get("refreshToken")) {
        fields.push("claudeAiOauth.refreshToken");
    }
    if oauth
        .get("expiresAt")
        .and_then(Value::as_i64)
        .is_some_and(|expires_at| expires_at <= 0)
    {
        fields.push("claudeAiOauth.expiresAt");
    }

    if fields.is_empty() {
        credential_health("healthy", fields)
    } else {
        credential_health("corrupt", fields)
    }
}

fn blank_oauth_token(value: Option<&Value>) -> bool {
    value
        .and_then(Value::as_str)
        .is_none_or(|token| token.trim().is_empty())
}

fn credential_health(status: &'static str, corrupt_fields: Vec<&'static str>) -> CredentialHealth {
    CredentialHealth {
        kind: "oauth",
        status,
        corrupt_fields,
    }
}

fn platform_limits(platform: &str) -> Vec<&'static str> {
    if platform == "linux" {
        vec![
            "environ is ptrace-gated; other-user and protected processes are unreadable",
            "procfs may hide processes entirely",
            "markers are spoofable env content",
        ]
    } else {
        vec![
            "env visible only for same-euid processes; platform binaries may hide it even own-user",
            "ps flattens argv and env; marker position is indistinguishable",
            "markers are spoofable argv or env content",
        ]
    }
}

fn assemble(
    raw: RawFacts,
    probed_at_ms: u64,
    collection_ms: u64,
    hostname: String,
    base_dir: BaseDir,
) -> Report {
    let probed_at_s = probed_at_ms / 1000;
    let mut marked_candidates = Vec::new();
    let mut adapter_candidates = Vec::new();
    for process in raw.processes {
        let token = token_fields(process.token.as_deref());
        let started_at_s = process
            .elapsed_s
            .and_then(|elapsed| probed_at_s.checked_sub(elapsed));
        let common = Candidate {
            pid: process.pid,
            ppid: process.ppid,
            pgid: process.pgid,
            lineage: token.lineage.clone(),
            lineage_raw: token.raw.clone(),
            lineage_raw_b64: token.raw_b64.clone(),
            evidence: process.evidence,
            executable: process
                .executable
                .as_deref()
                .map(|bytes| String::from_utf8_lossy(bytes).into_owned()),
            elapsed_s: process.elapsed_s,
            started_at_s,
            cwd: process
                .cwd
                .as_deref()
                .map(|bytes| String::from_utf8_lossy(bytes).into_owned()),
        };
        if process.token.is_some() {
            marked_candidates.push(common.clone());
        }
        for harness in process.harnesses {
            adapter_candidates.push(AdapterCandidate {
                pid: common.pid,
                harness: harness.clone(),
                ppid: common.ppid,
                pgid: common.pgid,
                lineage: common.lineage.clone(),
                lineage_raw: common.lineage_raw.clone(),
                lineage_raw_b64: common.lineage_raw_b64.clone(),
                evidence: common.evidence,
                executable: common.executable.clone(),
                elapsed_s: common.elapsed_s,
                started_at_s: common.started_at_s,
                cwd: common.cwd.clone(),
            });
        }
    }
    marked_candidates.sort_by_key(|candidate| candidate.pid);
    adapter_candidates.sort_by_key(|candidate| (candidate.pid, candidate.harness.clone()));
    let mut identity_candidates: BTreeMap<String, Vec<u32>> = BTreeMap::new();
    for candidate in &marked_candidates {
        if let Some(identity) = candidate
            .lineage
            .as_ref()
            .or(candidate.lineage_raw.as_ref())
        {
            identity_candidates
                .entry(identity.clone())
                .or_default()
                .push(candidate.pid);
        }
    }
    Report {
        schema: "tightbeam.probe.v1",
        probed_at_ms,
        collection_ms,
        host: Host {
            hostname,
            platform: raw.platform,
            probe_version: env!("CARGO_PKG_VERSION"),
        },
        base_dir,
        credential_health: BTreeMap::new(),
        marked_candidates,
        identity_candidates,
        adapter_candidates,
        epistemics: Epistemics {
            census_grade: "accident",
            absence_means: "possibly_laundered",
            lineage_is_claim: true,
            pids_scanned: raw.pids_scanned,
            pids_env_unreadable: raw.pids_env_unreadable,
            platform_limits: platform_limits(raw.platform),
            notes: raw.notes,
        },
    }
}

// An explicit --base-dir still wins; everything below it is the shared resolver.
// This read TIGHTBEAM_HOME only, so `doctor` reported on a different org than the
// installed service ran -- a health verdict about somebody else's install.
fn resolve_base_dir(value: Option<String>) -> PathBuf {
    value
        .map(PathBuf::from)
        .unwrap_or_else(crate::base_dir::resolve)
}

fn human(report: &Report) -> String {
    let mut lines = vec![format!(
        "{} ({}) — {} {}",
        report.host.hostname, report.host.platform, report.base_dir.path, report.base_dir.status
    )];
    for (provider, health) in &report.credential_health {
        if health.status == "corrupt" {
            lines.push(format!(
                "credential {provider} {}: CORRUPT ({})",
                health.kind,
                health.corrupt_fields.join(", ")
            ));
        } else {
            lines.push(format!(
                "credential {provider} {}: {}",
                health.kind, health.status
            ));
        }
    }
    if report.marked_candidates.is_empty() {
        lines.push("no marked candidates".to_owned());
    } else {
        for (identity, pids) in &report.identity_candidates {
            lines.push(format!("{identity}:"));
            for candidate in report
                .marked_candidates
                .iter()
                .filter(|candidate| pids.contains(&candidate.pid))
            {
                let uptime = candidate
                    .elapsed_s
                    .map_or_else(|| "?".to_owned(), |value| format!("{value}s"));
                lines.push(format!(
                    "  pid {} ppid {} up {} cwd {} exe {} {}",
                    candidate.pid,
                    candidate
                        .ppid
                        .map_or_else(|| "?".to_owned(), |v| v.to_string()),
                    uptime,
                    candidate.cwd.as_deref().unwrap_or("?"),
                    candidate.executable.as_deref().unwrap_or("?"),
                    candidate.evidence
                ));
            }
        }
    }
    let adapters = report
        .adapter_candidates
        .iter()
        .map(|candidate| format!("{}:{}", candidate.pid, candidate.harness))
        .collect::<Vec<_>>()
        .join(", ");
    lines.push(format!(
        "adapter candidates: {}",
        if adapters.is_empty() {
            "none"
        } else {
            &adapters
        }
    ));
    for note in &report.epistemics.notes {
        lines.push(format!("note: {note}"));
    }
    let unreadable = report
        .epistemics
        .pids_env_unreadable
        .map_or_else(String::new, |count| format!(" ({count} env-unreadable)"));
    lines.push(format!(
        "scanned {} pids{} — claims, not proof; absence may be laundered",
        report.epistemics.pids_scanned, unreadable
    ));
    lines.join("\n")
}

fn object(entries: impl IntoIterator<Item = (&'static str, Value)>) -> Value {
    Value::Object(
        entries
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value))
            .collect::<Map<_, _>>(),
    )
}

fn optional_u32(value: Option<u32>) -> Value {
    value.map_or(Value::Null, |value| Value::from(u64::from(value)))
}

fn optional_u64(value: Option<u64>) -> Value {
    value.map_or(Value::Null, Value::from)
}

fn optional_string(value: &Option<String>) -> Value {
    value
        .as_ref()
        .map_or(Value::Null, |value| Value::from(value.clone()))
}

fn candidate_value(candidate: &Candidate) -> Value {
    object([
        ("pid", Value::from(u64::from(candidate.pid))),
        ("ppid", optional_u32(candidate.ppid)),
        ("pgid", optional_u32(candidate.pgid)),
        ("lineage", optional_string(&candidate.lineage)),
        (
            "lineage_raw_b64",
            optional_string(&candidate.lineage_raw_b64),
        ),
        ("evidence", Value::from(candidate.evidence)),
        ("executable", optional_string(&candidate.executable)),
        ("elapsed_s", optional_u64(candidate.elapsed_s)),
        ("started_at_s", optional_u64(candidate.started_at_s)),
        ("cwd", optional_string(&candidate.cwd)),
    ])
}

fn adapter_candidate_value(candidate: &AdapterCandidate) -> Value {
    object([
        ("pid", Value::from(u64::from(candidate.pid))),
        ("harness", Value::from(candidate.harness.clone())),
        ("ppid", optional_u32(candidate.ppid)),
        ("pgid", optional_u32(candidate.pgid)),
        ("lineage", optional_string(&candidate.lineage)),
        (
            "lineage_raw_b64",
            optional_string(&candidate.lineage_raw_b64),
        ),
        ("evidence", Value::from(candidate.evidence)),
        ("executable", optional_string(&candidate.executable)),
        ("elapsed_s", optional_u64(candidate.elapsed_s)),
        ("started_at_s", optional_u64(candidate.started_at_s)),
        ("cwd", optional_string(&candidate.cwd)),
    ])
}

fn entries_value(entries: &Entries) -> Value {
    object([
        ("adapters", Value::from(entries.adapters)),
        ("assets", Value::from(entries.assets)),
        ("auth", Value::from(entries.auth)),
        ("bin", Value::from(entries.bin)),
        ("gateway.json", Value::from(entries.gateway_json)),
        ("homes", Value::from(entries.homes)),
        ("identity", Value::from(entries.identity)),
        ("staging", Value::from(entries.staging)),
        ("state.db", Value::from(entries.state_db)),
        ("work", Value::from(entries.work)),
    ])
}

fn credential_health_value(entries: &BTreeMap<String, CredentialHealth>) -> Value {
    Value::Object(
        entries
            .iter()
            .map(|(provider, health)| {
                (
                    provider.clone(),
                    object([
                        ("kind", Value::from(health.kind)),
                        ("status", Value::from(health.status)),
                        (
                            "corrupt_fields",
                            Value::Array(
                                health
                                    .corrupt_fields
                                    .iter()
                                    .map(|field| Value::from(*field))
                                    .collect(),
                            ),
                        ),
                    ]),
                )
            })
            .collect(),
    )
}

fn report_value(report: &Report) -> Value {
    let entries = &report.base_dir.entries;
    let identity_candidates = report
        .identity_candidates
        .iter()
        .map(|(identity, pids)| {
            (
                identity.clone(),
                Value::Array(
                    pids.iter()
                        .map(|pid| Value::from(u64::from(*pid)))
                        .collect(),
                ),
            )
        })
        .collect::<Map<_, _>>();
    object([
        ("schema", Value::from(report.schema)),
        ("probed_at_ms", Value::from(report.probed_at_ms)),
        ("collection_ms", Value::from(report.collection_ms)),
        (
            "host",
            object([
                ("hostname", Value::from(report.host.hostname.clone())),
                ("platform", Value::from(report.host.platform)),
                ("probe_version", Value::from(report.host.probe_version)),
            ]),
        ),
        (
            "base_dir",
            object([
                ("path", Value::from(report.base_dir.path.clone())),
                ("status", Value::from(report.base_dir.status)),
                ("entries", entries_value(entries)),
                (
                    "adapter_stderr_log_count",
                    report
                        .base_dir
                        .adapter_stderr_log_count
                        .map_or(Value::Null, |count| Value::from(count as u64)),
                ),
            ]),
        ),
        (
            "credential_health",
            credential_health_value(&report.credential_health),
        ),
        (
            "marked_candidates",
            Value::Array(
                report
                    .marked_candidates
                    .iter()
                    .map(candidate_value)
                    .collect(),
            ),
        ),
        ("identity_candidates", Value::Object(identity_candidates)),
        (
            "adapter_candidates",
            Value::Array(
                report
                    .adapter_candidates
                    .iter()
                    .map(adapter_candidate_value)
                    .collect(),
            ),
        ),
        (
            "epistemics",
            object([
                ("census_grade", Value::from(report.epistemics.census_grade)),
                (
                    "absence_means",
                    Value::from(report.epistemics.absence_means),
                ),
                (
                    "lineage_is_claim",
                    Value::from(report.epistemics.lineage_is_claim),
                ),
                (
                    "pids_scanned",
                    Value::from(report.epistemics.pids_scanned as u64),
                ),
                (
                    "pids_env_unreadable",
                    report
                        .epistemics
                        .pids_env_unreadable
                        .map_or(Value::Null, |count| Value::from(count as u64)),
                ),
                (
                    "platform_limits",
                    Value::Array(
                        report
                            .epistemics
                            .platform_limits
                            .iter()
                            .map(|limit| Value::from(*limit))
                            .collect(),
                    ),
                ),
                (
                    "notes",
                    Value::Array(
                        report
                            .epistemics
                            .notes
                            .iter()
                            .cloned()
                            .map(Value::from)
                            .collect(),
                    ),
                ),
            ]),
        ),
    ])
}

fn pretty_json(value: &Value) -> String {
    serde_json::to_string_pretty(value).expect("probe report serializes")
}

/// The doctor report, with the gateway's sentinel section when doctor asked for it.
fn report_json(report: &Report, sentinels: Option<Value>, event_paths: Option<Value>) -> String {
    let mut value = report_value(report);
    if let (Some(sentinels), Some(fields)) = (sentinels, value.as_object_mut()) {
        if let Some(cleanup) = sentinels.get("workspace_cleanup") {
            fields.insert("workspace_cleanup".to_owned(), cleanup.clone());
        }
        fields.insert("sentinels".to_owned(), sentinels);
    }
    if let (Some(event_paths), Some(fields)) = (event_paths, value.as_object_mut()) {
        fields.insert("event_paths".to_owned(), event_paths);
    }
    pretty_json(&value)
}

pub fn run(
    json: bool,
    base_dir: Option<String>,
    identity: &crate::args::Identity,
) -> Result<(), String> {
    let explicit_base_dir = base_dir.is_some();
    let wall = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_else(|error| {
            probe_warning(format_args!(
                "Probe clock read failed (SystemTimeError): {error}"
            ));
            Duration::ZERO
        });
    let probed_at_ms = u64::try_from(wall.as_millis()).unwrap_or(u64::MAX);
    let monotonic = Instant::now();
    let io = SystemIo;
    let resolved_base_dir = resolve_base_dir(base_dir);
    let (harness_catalog, harness_notes) = doctor_harness_catalog(&resolved_base_dir);
    let (mut raw, collection_failure) = match std::env::consts::OS {
        "linux" => (
            collect_linux(&io, std::process::id(), harness_catalog.as_ref())?,
            None,
        ),
        "macos" => match collect_darwin(&io, std::process::id(), harness_catalog.as_ref()) {
            Ok(raw) => {
                let failure = raw.collection_failure.clone();
                (raw, failure)
            }
            // A timed-out enumeration degrades the same way as a failed one: the
            // report still carries the credential, event-path and sentinel facts that
            // do not depend on the process list, and doctor still exits nonzero.
            Err(failed) => {
                let raw = darwin_enumeration_failed_facts(&failed);
                let failure = raw.collection_failure.clone();
                (raw, failure)
            }
        },
        _ => return Err("probe: unsupported platform".to_owned()),
    };
    raw.notes.extend(harness_notes);
    add_elapsed(&io, &mut raw);
    let hostname = hostname(&io, &mut raw.notes);
    let base_dir = inspect_base_dir(&io, &resolved_base_dir, &mut raw.notes);
    let mut report = assemble(raw, probed_at_ms, 0, hostname, base_dir);
    report.credential_health = inspect_credential_health(&resolved_base_dir);
    report.collection_ms = u64::try_from(monotonic.elapsed().as_millis()).unwrap_or(u64::MAX);
    let sentinels = doctor_sentinels(&resolved_base_dir, explicit_base_dir, identity);
    let event_paths = doctor_event_paths(&resolved_base_dir, explicit_base_dir);
    if json {
        println!(
            "{}",
            report_json(
                &report,
                Some(sentinel_value(&sentinels)),
                Some(event_paths_value(&event_paths))
            )
        );
    } else {
        println!("{}", human(&report));
        println!("{}", sentinel_lines(&sentinels).join("\n"));
        println!(
            "{}",
            workspace_cleanup_lines(&sentinel_value(&sentinels)["workspace_cleanup"]).join("\n")
        );
        println!("{}", event_paths_lines(&event_paths).join("\n"));
    }
    require_runnable_harness_cli(harness_catalog.as_ref())?;
    require_credential_integrity(&report.credential_health)?;
    match collection_failure {
        Some(failure) => Err(failure),
        None => Ok(()),
    }
}

fn doctor_event_paths(base_dir: &Path, explicit_base_dir: bool) -> Result<Value, String> {
    let endpoint = if explicit_base_dir {
        crate::dispatch::discover_from(base_dir)
    } else {
        crate::dispatch::discover()
    }?;
    let request = crate::dispatch::RequestSpec {
        path: "/version",
        body_json: String::new(),
        attempt_context: None,
        receipt_base_override: Some(base_dir.to_path_buf()),
    };
    let deadline = Instant::now() + std::time::Duration::from_secs(5);
    let version = crate::dispatch::send_to_with_deadline(&endpoint, &request, Some(deadline))?
        .ok_or("the gateway returned no health facts")?;
    version
        .get("eventPaths")
        .filter(|health| {
            health["count"].as_u64().is_some()
                && health["byLoop"].is_object()
                && health["recent"].is_array()
        })
        .cloned()
        .ok_or_else(|| "the gateway did not report event path health".to_owned())
}

fn event_paths_value(status: &Result<Value, String>) -> Value {
    match status {
        Ok(health) => {
            let mut health = health.clone();
            health["level"] = Value::from(if health["count"] == 0 {
                "pass"
            } else {
                "warning"
            });
            health
        }
        Err(reason) => object([("unavailable", Value::from(reason.clone()))]),
    }
}

fn event_paths_lines(status: &Result<Value, String>) -> Vec<String> {
    let health = match status {
        Ok(health) => health,
        Err(reason) => return vec![format!("[WARN] event paths: health unavailable ({reason})")],
    };
    if health["count"] == 0 {
        return vec!["[PASS] event paths: no missed events since start".to_owned()];
    }
    let counts = [
        ("wake", "wake scheduler"),
        ("recognition", "recognition retry"),
        ("bubble", "bubble"),
        ("lanes", "lanes"),
    ]
    .iter()
    .map(|(key, label)| format!("{label}={}", health["byLoop"][key]))
    .collect::<Vec<_>>()
    .join(", ");
    let mut lines = vec![format!(
        "[WARN] event paths: {} missed events since start; {counts}",
        health["count"]
    )];
    if let Some(recent) = health["recent"].as_array() {
        for miss in recent {
            let late = miss["lateMs"]
                .as_u64()
                .map(|ms| format!("{ms} ms late"))
                .unwrap_or_else(|| "lateness unknown".to_owned());
            lines.push(format!(
                "  {} record={} {late} at={} ms since epoch",
                miss["loop"].as_str().unwrap_or("unknown"),
                miss["recordId"],
                miss["at"]
            ));
        }
    }
    lines
}

fn workspace_cleanup_lines(health: &Value) -> Vec<String> {
    let mut lines = match health["count"].as_u64() {
        Some(0)
            if health["reasons"]
                .as_array()
                .is_none_or(|rows| rows.is_empty()) =>
        {
            vec!["[PASS] retired workspaces: cleanup complete".to_owned()]
        }
        Some(count) => {
            let mut lines = vec![format!(
                "[WARN] retired workspaces: {count} unfinished cleanups"
            )];
            if let Some(rows) = health["reasons"].as_array() {
                for row in rows {
                    lines.push(format!(
                        "  {}: {} ({})",
                        row["count"].as_u64().unwrap_or(0),
                        row["reason"].as_str().unwrap_or("cleanup pending"),
                        if row["completed"].as_bool().unwrap_or(false) {
                            "finished"
                        } else {
                            row["state"].as_str().unwrap_or("pending")
                        }
                    ));
                }
            }
            lines
        }
        None => vec![format!(
            "[WARN] retired workspaces: cleanup status unavailable ({})",
            health["unavailable"]
                .as_str()
                .unwrap_or("gateway did not report cleanup status")
        )],
    };

    if let Some(sessions) = health["sessions"].as_array() {
        for session in sessions {
            let key = session["session_key"].as_str().unwrap_or("unknown session");
            let state = session["cleanup"].as_str().unwrap_or("unknown");
            let blocker_state = session["blocker_state"]
                .as_str()
                .map(|value| format!(" ({value})"))
                .unwrap_or_default();
            let archive = session["archive_path"]
                .as_str()
                .unwrap_or("archive location unavailable");
            lines.push(format!(
                "  {state}{blocker_state} session={key} archive={archive}"
            ));
            if let Some(blockers) = session["blockers"].as_array() {
                for blocker in blockers {
                    lines.push(format!(
                        "    {} path={}",
                        blocker["reason"].as_str().unwrap_or("blocked"),
                        blocker["path"].as_str().unwrap_or("unknown")
                    ));
                }
            }
            if let Some(actions) = session["operator_actions"].as_array() {
                for action in actions.iter().filter_map(Value::as_str) {
                    lines.push(format!("    action: {action}"));
                }
            } else if let Some(action) = session["operator_action"].as_str() {
                lines.push(format!("    action: {action}"));
            }
        }
    }

    lines
}

/// What the gateway reports about this host's sentinels, or why it could not.
/// A stopped or unconfigured sentinel is reported, not a doctor failure: the
/// sentinel is optional and Tightbeam runs without it.
enum SentinelStatus {
    Listed(Value),
    Unavailable(String),
}

fn doctor_sentinels(
    base_dir: &Path,
    explicit_base_dir: bool,
    identity: &crate::args::Identity,
) -> SentinelStatus {
    let endpoint = if explicit_base_dir {
        crate::dispatch::discover_from(base_dir)
    } else {
        crate::dispatch::discover()
    };
    let endpoint = match endpoint {
        Ok(endpoint) => endpoint,
        Err(reason) => return SentinelStatus::Unavailable(reason),
    };
    let request = match crate::dispatch::build_request(&crate::args::Command::SentinelList {
        identity: identity.clone(),
    }) {
        Ok(request) => request,
        Err(reason) => return SentinelStatus::Unavailable(reason),
    };
    let request = request.with_doctor_attempt(base_dir);
    let deadline = Instant::now() + std::time::Duration::from_secs(5);
    match crate::dispatch::send_to_with_deadline(&endpoint, &request, Some(deadline)) {
        Ok(Some(value)) => SentinelStatus::Listed(value),
        Ok(None) => {
            SentinelStatus::Unavailable("the gateway returned no sentinel status".to_owned())
        }
        Err(reason) => SentinelStatus::Unavailable(reason),
    }
}

/// The sentinel section of `doctor --json`. The bundles' setup text belongs to
/// `learn` and `kungfu setup`; doctor carries the computed list.
fn sentinel_value(status: &SentinelStatus) -> Value {
    match status {
        SentinelStatus::Listed(value) => {
            let mut value = value.clone();
            if let Some(setups) = value.get_mut("setup").and_then(Value::as_array_mut) {
                for setup in setups {
                    if let Some(fields) = setup.as_object_mut() {
                        fields.remove("setup_text");
                    }
                }
            }
            value
        }
        SentinelStatus::Unavailable(reason) => {
            object([("unavailable", Value::from(reason.clone()))])
        }
    }
}

fn sentinel_lines(status: &SentinelStatus) -> Vec<String> {
    let value = match status {
        SentinelStatus::Unavailable(reason) => {
            return vec![format!(
                "sentinels: status unavailable ({reason}); run doctor from a session or select an identity on an organization credential"
            )];
        }
        SentinelStatus::Listed(value) => value,
    };
    let text = |value: &Value, key: &str| value.get(key).and_then(Value::as_str).map(str::to_owned);
    let host = text(value, "host").unwrap_or_else(|| "?".to_owned());
    let sentinels = value
        .get("sentinels")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if sentinels.is_empty() {
        return vec![format!("sentinels: none learned on {host}")];
    }

    let mut lines = Vec::new();
    for sentinel in &sentinels {
        let mut line = format!(
            "sentinel {} on {host}: {}",
            text(sentinel, "sentinel").unwrap_or_default(),
            text(sentinel, "state").unwrap_or_default()
        );
        let missing = sentinel
            .get("missing")
            .and_then(Value::as_array)
            .map(|names| names.iter().filter_map(Value::as_str).collect::<Vec<_>>())
            .unwrap_or_default();
        if !missing.is_empty() {
            line.push_str(&format!("; missing {}", missing.join(", ")));
        }
        if let Some(sha256) = text(sentinel, "command_sha256") {
            line.push_str(&format!("; command sha256 {sha256}"));
        }
        if let Some(reason) = text(sentinel, "reason") {
            line.push_str(&format!("; {reason}"));
        }
        lines.push(line);
    }
    for setup in value
        .get("setup")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let bundle = text(setup, "bundle").unwrap_or_default();
        let pending = setup
            .get("pending")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if pending.is_empty() {
            lines.push(format!("setup {bundle}: nothing pending"));
            continue;
        }
        if setup.get("setup_text").is_some_and(|text| !text.is_null()) {
            lines.push(format!(
                "setup {bundle}: steps are in `tightbeam kungfu setup {bundle}`"
            ));
        }
        for item in &pending {
            let setting = text(item, "setting").map_or_else(String::new, |name| format!(" {name}"));
            lines.push(format!(
                "setup {bundle}: {} {}{setting}: {}",
                text(item, "sentinel").unwrap_or_default(),
                text(item, "state").unwrap_or_default(),
                text(item, "action").unwrap_or_default()
            ));
        }
    }
    lines
}

fn require_credential_integrity(
    credential_health: &BTreeMap<String, CredentialHealth>,
) -> Result<(), String> {
    let Some((provider, health)) = credential_health
        .iter()
        .find(|(_provider, health)| health.status == "corrupt")
    else {
        return Ok(());
    };
    Err(format!(
        "doctor: banked OAuth credential for {provider} is CORRUPT ({}); run tightbeam onboard {provider}",
        health.corrupt_fields.join(", ")
    ))
}

fn require_runnable_harness_cli(
    catalog: Option<&crate::harnesses::HarnessCatalog>,
) -> Result<(), String> {
    let Some(catalog) = catalog else {
        return Err(
            "doctor: could not check harnesses; cannot establish that a harness can run".to_owned(),
        );
    };
    let search_path = std::env::var("PATH").unwrap_or_default();
    if catalog
        .harnesses
        .iter()
        .any(|harness| crate::preflight::on_path(&harness.cli_binary, &search_path).is_some())
    {
        Ok(())
    } else {
        Err(
            "doctor: no registered harness CLI is available on PATH; no harness can run a turn"
                .to_owned(),
        )
    }
}

fn doctor_harness_catalog(
    base_dir: &Path,
) -> (Option<crate::harnesses::HarnessCatalog>, Vec<String>) {
    doctor_harness_catalog_from(crate::harnesses::load_for_doctor(base_dir))
}

fn doctor_harness_catalog_from(
    result: crate::harnesses::DoctorCatalog,
) -> (Option<crate::harnesses::HarnessCatalog>, Vec<String>) {
    match result {
        crate::harnesses::DoctorCatalog::Live(catalog) => (
            Some(catalog),
            vec!["harness catalog: live gateway".to_owned()],
        ),
        crate::harnesses::DoctorCatalog::GatewayError(reason) => (None, vec![reason]),
        crate::harnesses::DoctorCatalog::Fallback {
            catalog,
            source,
            reason,
        } => {
            let search_path = std::env::var("PATH").unwrap_or_default();
            let notes = fallback_harness_notes(&catalog, source, reason, &search_path);
            (Some(catalog), notes)
        }
    }
}

fn fallback_harness_notes(
    catalog: &crate::harnesses::HarnessCatalog,
    source: &str,
    reason: String,
    search_path: &str,
) -> Vec<String> {
    let mut notes = vec![format!("harness catalog: fallback ({source})"), reason];
    notes.extend(catalog.harnesses.iter().map(|harness| {
        match crate::preflight::on_path(&harness.cli_binary, search_path) {
            Some(path) => format!(
                "harness {}: {} is present at {}",
                harness.wire_name,
                harness.cli_binary,
                path.display()
            ),
            None => format!(
                "harness {}: {} is missing from PATH; install it and run Tight Beam again",
                harness.wire_name, harness.cli_binary
            ),
        }
    }));
    notes
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn doctor_names_unfinished_workspace_cleanups() {
        let lines = workspace_cleanup_lines(
            &serde_json::json!({"count": 1, "reasons": [{"count": 1, "reason": "archive move failed", "completed": false}]}),
        );
        assert!(lines[0].contains("1 unfinished"));
        assert!(lines[1].contains("1: archive move failed"));
        let finished = workspace_cleanup_lines(
            &serde_json::json!({"count": 0, "reasons": [{"count": 3, "reason": "artifact_missing", "completed": true}]}),
        );
        assert!(finished[0].contains("[WARN]"));
        assert!(finished[1].contains("3: artifact_missing (finished)"));
        assert!(workspace_cleanup_lines(&serde_json::json!({"count": 0}))[0].contains("[PASS]"));
        assert!(
            workspace_cleanup_lines(&serde_json::json!({"unavailable": "offline"}))[0]
                .contains("offline")
        );
    }

    #[test]
    fn doctor_surfaces_stuck_cleanup_paths_and_recovery_action() {
        let lines = workspace_cleanup_lines(&serde_json::json!({
            "count": 1,
            "reasons": [{"count": 1, "reason": "entry_remove_failed", "state": "blocked", "completed": false}],
            "sessions": [{
                "session_key": "retired-session",
                "cleanup": "blocked",
                "blocker_state": "stuck",
                "archive_path": "/archive/retired-session",
                "blockers": [{"reason": "entry_remove_failed", "path": "cache/file"}],
                "operator_action": "Resolve the filesystem error, then retry."
            }]
        }));
        assert!(
            lines
                .iter()
                .any(|line| line.contains("blocked (stuck) session=retired-session"))
        );
        assert!(
            lines
                .iter()
                .any(|line| line.contains("entry_remove_failed path=cache/file"))
        );
        assert!(lines.iter().any(|line| line.contains("then retry")));
    }

    #[test]
    fn doctor_includes_completed_cleanup_and_archive_location() {
        let lines = workspace_cleanup_lines(&serde_json::json!({
            "count": 0,
            "reasons": [],
            "sessions": [{
                "session_key": "retired-session",
                "cleanup": "completed",
                "archive_path": "/archive/retired-session",
                "blockers": []
            }]
        }));
        assert!(
            lines
                .iter()
                .any(|line| line.contains("completed session=retired-session"))
        );
        assert!(
            lines
                .iter()
                .any(|line| line.contains("archive=/archive/retired-session"))
        );
    }

    #[test]
    fn event_paths_pass_at_clean_start_and_warn_with_recorded_misses() {
        let clean = Ok(serde_json::json!({
            "count": 0,
            "byLoop": {"wake": 0, "recognition": 0, "bubble": 0, "lanes": 0},
            "recent": []
        }));
        assert_eq!(
            event_paths_lines(&clean),
            vec!["[PASS] event paths: no missed events since start"]
        );
        assert_eq!(event_paths_value(&clean)["level"], "pass");
        let missed = Ok(serde_json::json!({
            "count": 1,
            "byLoop": {"wake": 1, "recognition": 0, "bubble": 0, "lanes": 0},
            "recent": [{"loop": "wake", "recordId": "wake-missed", "lateMs": 65000, "at": 1700000000000_u64}]
        }));
        let lines = event_paths_lines(&missed);
        assert!(lines[0].contains("[WARN] event paths: 1 missed events since start"));
        assert!(lines[0].contains("wake scheduler=1, recognition retry=0, bubble=0, lanes=0"));
        assert!(lines[1].contains("wake-missed"));
        assert!(lines[1].contains("65000 ms late"));
        assert!(lines[1].contains("1700000000000"));
        assert_eq!(event_paths_value(&missed)["level"], "warning");
    }

    #[test]
    fn unavailable_event_health_never_claims_a_clean_start() {
        let unavailable = Err("gateway unavailable".to_owned());
        assert!(event_paths_lines(&unavailable)[0].contains("health unavailable"));
        assert!(event_paths_value(&unavailable).get("level").is_none());
    }

    use std::os::unix::fs::PermissionsExt;

    fn doctor_credential_root() -> PathBuf {
        std::env::temp_dir().join(format!(
            "tightbeam-doctor-credential-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }

    fn bank_anthropic(root: &Path, kind: Option<&str>, oauth: Value) {
        let store = root.join("auth").join("claude");
        fs::create_dir_all(store.join(".tightbeam")).unwrap();
        let mut metadata = serde_json::json!({"onboarded": true});
        if let Some(kind) = kind {
            metadata["kind"] = Value::from(kind);
        }
        fs::write(
            store.join(".tightbeam").join("credential.json"),
            serde_json::to_vec(&metadata).unwrap(),
        )
        .unwrap();
        fs::write(
            store.join(".credentials.json"),
            serde_json::to_vec(&serde_json::json!({"claudeAiOauth": oauth})).unwrap(),
        )
        .unwrap();
    }

    fn stat(ppid: u32, pgid: u32, start: u64) -> Vec<u8> {
        let mut fields = vec!["S".to_owned(), ppid.to_string(), pgid.to_string()];
        fields.extend((6..=21).map(|_| "0".to_owned()));
        fields.push(start.to_string());
        format!("1 (odd ) ( comm) {}", fields.join(" ")).into_bytes()
    }

    fn process_start_time(seconds: libc::time_t) -> ProcessStartTime {
        ProcessStartTime {
            seconds,
            microseconds: 123,
        }
    }

    #[test]
    fn doctor_reports_sentinel_state_and_pending_setup_without_values_or_text() {
        let listed = SentinelStatus::Listed(serde_json::json!({
            "host": "example-host",
            "sentinels": [
                {"sentinel": "example-bundle/watch", "state": "stopped", "requires": ["EXAMPLE_A", "EXAMPLE_B"],
                 "missing": ["EXAMPLE_B"], "command_sha256": "abc123", "started_at": 1, "reason": "exited 5 times"},
                {"sentinel": "other-bundle/watch", "state": "enabled", "requires": [], "missing": [],
                 "command_sha256": null, "started_at": null, "reason": null}
            ],
            "setup": [
                {"bundle": "example-bundle", "host": "example-host", "setup_text": "Long setup steps.",
                 "sentinels": ["example-bundle/watch"],
                 "pending": [
                    {"sentinel": "example-bundle/watch", "state": "setting-missing", "setting": "EXAMPLE_B",
                     "action": "run: tightbeam host-env-set --sentinel example-bundle/watch EXAMPLE_B=<value>"},
                    {"sentinel": "example-bundle/watch", "state": "stopped", "reason": "exited 5 times",
                     "action": "run: tightbeam sentinel enable example-bundle/watch"}
                 ]},
                {"bundle": "other-bundle", "host": "example-host", "setup_text": null,
                 "sentinels": ["other-bundle/watch"], "pending": []}
            ]
        }));

        assert_eq!(
            sentinel_lines(&listed),
            vec![
                "sentinel example-bundle/watch on example-host: stopped; missing EXAMPLE_B; command sha256 abc123; exited 5 times",
                "sentinel other-bundle/watch on example-host: enabled",
                "setup example-bundle: steps are in `tightbeam kungfu setup example-bundle`",
                "setup example-bundle: example-bundle/watch setting-missing EXAMPLE_B: run: tightbeam host-env-set --sentinel example-bundle/watch EXAMPLE_B=<value>",
                "setup example-bundle: example-bundle/watch stopped: run: tightbeam sentinel enable example-bundle/watch",
                "setup other-bundle: nothing pending",
            ]
        );
        let value = sentinel_value(&listed);
        assert!(value["setup"][0].get("setup_text").is_none());
        assert_eq!(value["setup"][0]["pending"].as_array().unwrap().len(), 2);

        assert_eq!(
            sentinel_lines(&SentinelStatus::Listed(
                serde_json::json!({"host": "example-host", "sentinels": [], "setup": []})
            )),
            vec!["sentinels: none learned on example-host"]
        );
        let offline = SentinelStatus::Unavailable("connection refused".to_owned());
        assert_eq!(
            sentinel_lines(&offline),
            vec![
                "sentinels: status unavailable (connection refused); run doctor from a session or select an identity on an organization credential"
            ]
        );
        assert_eq!(
            sentinel_value(&offline),
            serde_json::json!({"unavailable": "connection refused"})
        );
    }

    #[test]
    fn offline_doctor_reports_gateway_and_each_registered_cli_from_path() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam-offline-doctor-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&root).unwrap();
        let codex = root.join("codex");
        fs::write(&codex, "#!/bin/sh\nexit 0\n").unwrap();
        let mut permissions = fs::metadata(&codex).unwrap().permissions();
        permissions.set_mode(0o755);
        fs::set_permissions(&codex, permissions).unwrap();

        let catalog = crate::harnesses::local_registry().unwrap();
        let notes = fallback_harness_notes(
            &catalog,
            "embedded registry",
            "gateway route unavailable".to_owned(),
            root.to_str().unwrap(),
        );

        assert_eq!(notes[0], "harness catalog: fallback (embedded registry)");
        assert!(notes.iter().any(|note| note
            == "harness claude: claude is missing from PATH; install it and run Tight Beam again"));
        assert!(
            notes
                .iter()
                .any(|note| note
                    == &format!("harness codex: codex is present at {}", codex.display()))
        );

        fs::remove_dir_all(root).unwrap();
    }

    fn doctor_with_gateway_reply(body: &'static str) -> (Vec<String>, Vec<String>) {
        use std::io::{Read, Write};
        use std::net::TcpListener;

        let root = doctor_credential_root();
        fs::create_dir_all(&root).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        fs::write(
            root.join("gateway.json"),
            serde_json::json!({"port": port, "cliToken": "fixture"}).to_string(),
        )
        .unwrap();
        fs::write(
            root.join("harnesses.json"),
            r#"[{"id":"cached","wire_name":"cached","install_package":"pkg","cli_binary":"cached-cli","process_markers":[]}]"#,
        )
        .unwrap();

        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0; 4096];
            let _ = stream.read(&mut request).unwrap();
            write!(
                stream,
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            )
            .unwrap();
        });
        let (catalog, notes) = doctor_harness_catalog(&root);
        server.join().unwrap();
        fs::remove_dir_all(root).unwrap();
        (catalog.unwrap().names(), notes)
    }

    #[test]
    fn doctor_prefers_and_labels_the_live_catalog() {
        let (names, notes) = doctor_with_gateway_reply(
            r#"[{"id":"current","wire_name":"current","install_package":"pkg","cli_binary":"current-cli","process_markers":[]}]"#,
        );

        assert_eq!(names, ["current"]);
        assert_eq!(notes, ["harness catalog: live gateway"]);
    }

    #[test]
    fn doctor_labels_the_cached_fallback_and_names_the_bad_reply() {
        let (names, notes) = doctor_with_gateway_reply(r#"[{"id":"incomplete"}]"#);

        assert_eq!(names, ["cached"]);
        assert_eq!(notes[0], "harness catalog: fallback (cached catalog)");
        assert!(notes[1].contains("missing process_markers"), "{notes:?}");
    }

    #[test]
    fn doctor_labels_the_embedded_fallback_when_no_gateway_is_configured() {
        let (catalog, notes) = doctor_harness_catalog(&doctor_credential_root());

        assert_eq!(catalog.unwrap().names(), ["claude", "codex", "pi"]);
        assert_eq!(notes[0], "harness catalog: fallback (embedded registry)");
        assert!(notes[1].contains("gateway.json"), "{notes:?}");
    }

    #[test]
    fn unavailable_harness_checks_are_named_and_fail_doctor() {
        let reason = r#"harness checks unavailable: {"error":{"code":"auth_failed"}}"#;
        let (catalog, notes) = doctor_harness_catalog_from(
            crate::harnesses::DoctorCatalog::GatewayError(reason.to_owned()),
        );

        assert_eq!(notes, vec![reason]);
        assert!(!notes[0].contains("run tightbeam doctor"));
        let error = require_runnable_harness_cli(catalog.as_ref()).unwrap_err();
        assert_eq!(
            error,
            "doctor: could not check harnesses; cannot establish that a harness can run"
        );
        assert!(!error.contains("no registered harness CLI is available"));
    }

    #[test]
    fn banked_oauth_hollow_fields_are_structured_corrupt_and_fail_doctor() {
        let root = doctor_credential_root();
        let cases = [
            (
                serde_json::json!({
                    "accessToken": "",
                    "refreshToken": "refresh-ok",
                    "expiresAt": 4_102_444_800_000_i64
                }),
                "claudeAiOauth.accessToken",
            ),
            (
                serde_json::json!({
                    "accessToken": "access-ok",
                    "refreshToken": "",
                    "expiresAt": 4_102_444_800_000_i64
                }),
                "claudeAiOauth.refreshToken",
            ),
            (
                serde_json::json!({
                    "accessToken": "access-ok",
                    "refreshToken": "refresh-ok",
                    "expiresAt": 0
                }),
                "claudeAiOauth.expiresAt",
            ),
        ];

        for (oauth, expected_field) in cases {
            bank_anthropic(&root, Some("subscription"), oauth);
            let health = inspect_credential_health(&root);
            let anthropic = &health["anthropic"];
            assert_eq!(anthropic.status, "corrupt");
            assert_eq!(anthropic.corrupt_fields, vec![expected_field]);
            assert!(require_credential_integrity(&health).is_err());
        }

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn omitted_refresh_and_recorded_api_key_are_not_corrupt_oauth() {
        let root = doctor_credential_root();
        bank_anthropic(
            &root,
            Some("subscription"),
            serde_json::json!({
                "accessToken": "setup-token",
                "expiresAt": 4_102_444_800_000_i64
            }),
        );
        let health = inspect_credential_health(&root);
        assert_eq!(health["anthropic"].status, "healthy");
        assert!(health["anthropic"].corrupt_fields.is_empty());
        assert!(require_credential_integrity(&health).is_ok());

        bank_anthropic(
            &root,
            Some("api_key"),
            serde_json::json!({"accessToken": "", "refreshToken": "", "expiresAt": 0}),
        );
        let health = inspect_credential_health(&root);
        assert_eq!(health["anthropic"].status, "not_oauth");
        assert!(require_credential_integrity(&health).is_ok());

        fs::remove_dir_all(root).unwrap();
    }

    #[derive(Default)]
    struct FakeIo {
        pids: Vec<u32>,
        reads: BTreeMap<(u32, String), Result<Vec<u8>, io::ErrorKind>>,
        read_sequences:
            std::cell::RefCell<BTreeMap<(u32, String), Vec<Result<Vec<u8>, io::ErrorKind>>>>,
        links: BTreeMap<(u32, String), Result<Vec<u8>, io::ErrorKind>>,
        start_time_sequences: std::cell::RefCell<BTreeMap<u32, Vec<io::Result<ProcessStartTime>>>>,
        commands: std::cell::RefCell<Vec<Result<Vec<u8>, CommandFailure>>>,
        programs: std::cell::RefCell<Vec<String>>,
        metadata_error: Option<io::ErrorKind>,
        directory_error: Option<io::ErrorKind>,
    }

    impl ProbeIo for FakeIo {
        fn proc_pids(&self) -> io::Result<Vec<u32>> {
            Ok(self.pids.clone())
        }
        fn proc_read(&self, pid: u32, name: &str) -> io::Result<Vec<u8>> {
            if let Some(sequence) = self
                .read_sequences
                .borrow_mut()
                .get_mut(&(pid, name.to_owned()))
                && !sequence.is_empty()
            {
                return sequence.remove(0).map_err(io::Error::from);
            }
            self.reads
                .get(&(pid, name.to_owned()))
                .cloned()
                .unwrap_or(Err(io::ErrorKind::NotFound))
                .map_err(io::Error::from)
        }
        fn proc_read_link(&self, pid: u32, name: &str) -> io::Result<Vec<u8>> {
            self.links
                .get(&(pid, name.to_owned()))
                .cloned()
                .unwrap_or(Err(io::ErrorKind::NotFound))
                .map_err(io::Error::from)
        }
        fn path_metadata(&self, _path: &Path) -> io::Result<()> {
            self.metadata_error.map_or(Ok(()), |kind| Err(kind.into()))
        }
        fn directory_names(&self, _path: &Path) -> io::Result<Vec<OsString>> {
            self.directory_error
                .map_or_else(|| Ok(Vec::new()), |kind| Err(kind.into()))
        }
        fn process_start_time(&self, pid: u32) -> io::Result<ProcessStartTime> {
            self.start_time_sequences
                .borrow_mut()
                .get_mut(&pid)
                .and_then(|sequence| (!sequence.is_empty()).then(|| sequence.remove(0)))
                .unwrap_or(Ok(process_start_time(1)))
        }
        fn command(
            &self,
            program: &str,
            _args: &[OsString],
            _deadline: Duration,
        ) -> Result<Vec<u8>, CommandFailure> {
            self.programs.borrow_mut().push(program.to_owned());
            self.commands.borrow_mut().remove(0)
        }
    }

    #[test]
    fn marker_codec_and_raw_policy() {
        let value = token_fields(Some(b"tb1-cmVzaWRlbnRAbGFiMQ"));
        assert_eq!(value.lineage.as_deref(), Some("resident@lab1"));
        assert_eq!(
            value.raw_b64.as_deref(),
            Some("dGIxLWNtVnphV1JsYm5SQWJHRmlNUQ==")
        );
        assert_eq!(token_fields(Some(b"tb2-any")).lineage, None);
        assert_eq!(token_fields(Some(b"tb1-!!!")).lineage, None);
        let invalid = token_fields(Some(b"tb2-\xff"));
        assert_eq!(invalid.raw.as_deref(), Some("tb2-�"));
        assert_eq!(invalid.raw_b64.as_deref(), Some("dGIyLf8="));
        assert_eq!(token_fields(Some(&vec![b'x'; 300])).raw.unwrap().len(), 256);
    }

    #[test]
    fn fixture_process_marker_comes_from_the_projection() {
        assert_eq!(
            adapter_harnesses(
                b"node fixture-acp",
                Some(&crate::harnesses::catalog().unwrap())
            ),
            vec!["fixture".to_owned()]
        );
        assert!(
            adapter_harnesses(
                b"node absent-acp",
                Some(&crate::harnesses::catalog().unwrap())
            )
            .is_empty()
        );
    }

    #[test]
    fn environ_is_exact_and_stat_uses_last_paren() {
        assert_eq!(
            exact_environ_token(b"X_TIGHTBEAM_LINEAGE=no\0TIGHTBEAM_LINEAGE=yes\0"),
            Some(b"yes".to_vec())
        );
        assert_eq!(exact_environ_token(b"X_TIGHTBEAM_LINEAGE=no\0"), None);
        assert_eq!(parse_stat(&stat(2, 3, 99)), Some((2, 3, 99)));
    }

    #[test]
    fn darwin_boundary_and_prefer_decodable() {
        assert_eq!(preferred_token(b"x 'TIGHTBEAM_LINEAGE=bad"), None);
        assert_eq!(preferred_token(b"xTIGHTBEAM_LINEAGE=bad"), None);
        assert_eq!(
            preferred_token(b" TIGHTBEAM_LINEAGE=bad TIGHTBEAM_LINEAGE=tb1-YUBi"),
            Some(b"tb1-YUBi".to_vec())
        );
        assert_eq!(
            preferred_token(b"TIGHTBEAM_LINEAGE=first TIGHTBEAM_LINEAGE=second"),
            Some(b"first".to_vec())
        );
    }

    #[test]
    fn darwin_rows_distinguish_spoofable_marker_and_unmarked_adapter_evidence() {
        let (rows, unparseable_rows) = parse_darwin_pass1(
            b"7 node TIGHTBEAM_LINEAGE=tb1-YUBi\n\
              8 codex-acp\n",
            999,
            Some(&crate::harnesses::catalog().unwrap()),
        );
        assert_eq!(unparseable_rows, 0);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].evidence, "argv_or_env_indistinguishable");
        assert_eq!(rows[1].evidence, "none_observed");
    }

    #[test]
    fn darwin_enumeration_does_not_require_formatted_start_time() {
        let (rows, unparseable_rows) = parse_darwin_pass1(
            b"7 node codex-acp\n",
            999,
            Some(&crate::harnesses::catalog().unwrap()),
        );
        assert_eq!(unparseable_rows, 0);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].pid, 7);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn darwin_sysctl_reads_numeric_start_time_for_current_process() {
        let start = darwin_process_start_time(std::process::id()).unwrap();
        assert!(start.seconds > 0);
        assert!((0..1_000_000).contains(&start.microseconds));
    }

    #[test]
    fn parsers_handle_spaces_lsof_and_etime() {
        let (pass2, malformed) = parse_pass2(b" 7 1 7 /path with spaces\nbad 1 7 opaque\n");
        assert_eq!(malformed, 1);
        assert_eq!(pass2.get(&7).unwrap().2, b"/path with spaces");
        assert_eq!(
            parse_lsof(b"p7\nn/tmp/a b\n").0.get(&7),
            Some(&b"/tmp/a b".to_vec())
        );
        for (input, expected) in [
            (b"00:03".as_slice(), Some(3)),
            (b"59:59", Some(3599)),
            (b"2:00:00", Some(7200)),
            (b"3-12:00:01", Some(302_401)),
            (b"99:99", None),
            (b"garbage", None),
        ] {
            assert_eq!(parse_etime(input), expected);
        }
    }

    #[test]
    fn linux_retention_and_dual_harness_rows() {
        let mut io = FakeIo {
            pids: vec![10, 11, 12],
            ..FakeIo::default()
        };
        for pid in [10, 11, 12] {
            io.reads.insert((pid, "stat".into()), Ok(stat(1, pid, 5)));
        }
        io.reads.insert(
            (10, "environ".into()),
            Ok(b"TIGHTBEAM_LINEAGE=tb1-YUBi\0".to_vec()),
        );
        io.reads.insert((10, "cmdline".into()), Ok(Vec::new()));
        io.reads
            .insert((11, "environ".into()), Err(io::ErrorKind::PermissionDenied));
        io.reads.insert(
            (11, "cmdline".into()),
            Ok(b"npm claude-agent-acp codex-acp".to_vec()),
        );
        io.reads
            .insert((12, "environ".into()), Err(io::ErrorKind::PermissionDenied));
        io.reads
            .insert((12, "cmdline".into()), Ok(b"other".to_vec()));
        let raw = collect_linux(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        assert_eq!(raw.pids_scanned, 3);
        assert_eq!(raw.pids_env_unreadable, Some(2));
        assert_eq!(raw.processes.len(), 2);
        assert_eq!(raw.processes[1].evidence, "env_unreadable");
        assert_eq!(raw.processes[1].harnesses, vec!["claude", "codex"]);
        assert_eq!(raw.processes[0].executable, None);
        assert_eq!(raw.processes[0].cwd, None);
    }

    #[test]
    fn linux_drops_environ_and_cmdline_enoent_but_keeps_cmdline_io_claim() {
        let mut io = FakeIo {
            pids: vec![20, 21, 22],
            ..FakeIo::default()
        };
        for pid in [20, 21, 22] {
            io.reads.insert((pid, "stat".into()), Ok(stat(1, pid, 9)));
        }
        io.reads
            .insert((20, "environ".into()), Err(io::ErrorKind::NotFound));
        io.reads.insert(
            (21, "environ".into()),
            Ok(b"TIGHTBEAM_LINEAGE=tb1-YUBi\0".to_vec()),
        );
        io.reads
            .insert((21, "cmdline".into()), Err(io::ErrorKind::NotFound));
        io.reads.insert(
            (22, "environ".into()),
            Ok(b"TIGHTBEAM_LINEAGE=tb1-YUBi\0".to_vec()),
        );
        io.reads
            .insert((22, "cmdline".into()), Err(io::ErrorKind::PermissionDenied));
        let raw = collect_linux(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        assert_eq!(raw.pids_scanned, 3);
        assert_eq!(raw.processes.len(), 1);
        assert_eq!(raw.processes[0].pid, 22);
        assert_eq!(raw.processes[0].evidence, "environ_exact");
        assert_eq!(raw.notes.len(), 1);
        assert!(raw.notes[0].starts_with("proc cmdline read failed (PermissionDenied:"));
        assert!(raw.notes[0].ends_with("count=1"));
        assert!(!raw.notes[0].contains("tb1-YUBi"));
    }

    #[test]
    fn linux_drops_candidate_when_restat_starttime_changes() {
        let mut io = FakeIo {
            pids: vec![30],
            ..FakeIo::default()
        };
        io.read_sequences.borrow_mut().insert(
            (30, "stat".into()),
            vec![Ok(stat(1, 30, 9)), Ok(stat(1, 30, 10))],
        );
        io.reads.insert(
            (30, "environ".into()),
            Ok(b"TIGHTBEAM_LINEAGE=tb1-YUBi\0".to_vec()),
        );
        io.reads.insert((30, "cmdline".into()), Ok(Vec::new()));
        assert!(
            collect_linux(&io, 999, Some(&crate::harnesses::catalog().unwrap()))
                .unwrap()
                .processes
                .is_empty()
        );
    }

    #[test]
    fn linux_drops_candidate_when_restat_errors() {
        let mut io = FakeIo {
            pids: vec![31],
            ..FakeIo::default()
        };
        io.read_sequences.borrow_mut().insert(
            (31, "stat".into()),
            vec![Ok(stat(1, 31, 9)), Err(io::ErrorKind::PermissionDenied)],
        );
        io.reads.insert(
            (31, "environ".into()),
            Ok(b"TIGHTBEAM_LINEAGE=tb1-YUBi\0".to_vec()),
        );
        io.reads.insert((31, "cmdline".into()), Ok(Vec::new()));
        assert!(
            collect_linux(&io, 999, Some(&crate::harnesses::catalog().unwrap()))
                .unwrap()
                .processes
                .is_empty()
        );
    }

    #[test]
    fn linux_excludes_own_pid_from_candidate_set() {
        let mut io = FakeIo {
            pids: vec![40, 41],
            ..FakeIo::default()
        };
        for pid in [40, 41] {
            io.reads.insert((pid, "stat".into()), Ok(stat(1, pid, 9)));
            io.reads.insert(
                (pid, "environ".into()),
                Ok(b"TIGHTBEAM_LINEAGE=tb1-YUBi\0".to_vec()),
            );
            io.reads.insert((pid, "cmdline".into()), Ok(Vec::new()));
        }
        let raw = collect_linux(&io, 40, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        assert_eq!(raw.pids_scanned, 2);
        assert_eq!(
            raw.processes.iter().map(|row| row.pid).collect::<Vec<_>>(),
            vec![41]
        );
    }

    #[test]
    fn darwin_deadline_degradation_retains_rows_and_successful_absence_drops() {
        let pass1 = b"7 node codex-acp TIGHTBEAM_LINEAGE=tb1-YUBi\n".to_vec();
        let io = FakeIo {
            commands: std::cell::RefCell::new(vec![
                Ok(pass1.clone()),
                Err(CommandFailure::Timeout),
                Err(CommandFailure::Failed("exit status: 1".to_owned())),
            ]),
            ..FakeIo::default()
        };
        let raw = collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        assert_eq!(raw.processes.len(), 1);
        assert_eq!(raw.processes[0].ppid, None);
        assert_eq!(raw.processes[0].executable, None);
        assert_eq!(raw.processes[0].cwd, None);
        assert_eq!(
            raw.notes,
            vec![
                "ps pass 2 timed out",
                "probe: /usr/sbin/lsof failed (exit status: 1)"
            ]
        );
        assert_eq!(
            raw.collection_failure.as_deref(),
            Some("probe: /usr/sbin/lsof failed (exit status: 1)")
        );
        assert_eq!(
            io.programs.borrow().as_slice(),
            ["ps", "ps", "/usr/sbin/lsof"]
        );

        let io = FakeIo {
            commands: std::cell::RefCell::new(vec![Ok(pass1), Ok(Vec::new()), Ok(Vec::new())]),
            ..FakeIo::default()
        };
        assert!(
            collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap()))
                .unwrap()
                .processes
                .is_empty()
        );
    }

    #[test]
    fn darwin_drops_candidate_when_final_kernel_start_time_changes() {
        let io = FakeIo {
            commands: std::cell::RefCell::new(vec![
                Ok(b"7 node codex-acp\n".to_vec()),
                Ok(b"7 1 7 /usr/local/bin/node\n".to_vec()),
                Ok(b"p7\nfcwd\nn/tmp/work\n".to_vec()),
                Ok(b"7 00:03\n".to_vec()),
            ]),
            start_time_sequences: std::cell::RefCell::new(BTreeMap::from([(
                7,
                vec![Ok(process_start_time(1)), Ok(process_start_time(2))],
            )])),
            ..FakeIo::default()
        };
        let mut raw =
            collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        add_elapsed(&io, &mut raw);
        assert!(raw.processes.is_empty());
    }

    #[test]
    fn darwin_retains_candidate_with_failure_note_when_identity_check_fails() {
        let io = FakeIo {
            commands: std::cell::RefCell::new(vec![
                Ok(b"7 node codex-acp\n".to_vec()),
                Ok(b"7 1 7 /usr/local/bin/node\n".to_vec()),
                Ok(b"p7\nfcwd\nn/tmp/work\n".to_vec()),
                Ok(b"7 00:03\n".to_vec()),
            ]),
            start_time_sequences: std::cell::RefCell::new(BTreeMap::from([(
                7,
                vec![
                    Ok(process_start_time(1)),
                    Err(io::ErrorKind::PermissionDenied.into()),
                ],
            )])),
            ..FakeIo::default()
        };
        let mut raw =
            collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        add_elapsed(&io, &mut raw);
        assert_eq!(raw.processes.len(), 1);
        assert_eq!(raw.processes[0].pid, 7);
        assert_eq!(raw.notes.len(), 1);
        assert!(raw.notes[0].starts_with("sysctl identity failed for pid 7 (PermissionDenied:"));
        let report = assemble(
            raw,
            1,
            2,
            "host".to_owned(),
            BaseDir {
                path: "/tmp/tightbeam".to_owned(),
                status: "absent",
                entries: entries_with("absent"),
                adapter_stderr_log_count: None,
            },
        );
        assert!(human(&report).contains("note: sysctl identity failed for pid 7"));
    }

    #[test]
    fn darwin_retains_candidate_and_notes_initial_sysctl_failure() {
        for (failure, message) in [
            (
                io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    KinfoProcFailure::NoSizingRecord,
                ),
                "sizing query returned no kinfo_proc",
            ),
            (
                io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    KinfoProcFailure::TruncatedRead,
                ),
                "read returned truncated kinfo_proc",
            ),
            (
                io::Error::new(io::ErrorKind::UnexpectedEof, "private-identity-marker"),
                "unexpected end of file",
            ),
        ] {
            let io = FakeIo {
                commands: std::cell::RefCell::new(vec![
                    Ok(b"7 node codex-acp\n".to_vec()),
                    Ok(b"7 1 7 /usr/local/bin/node\n".to_vec()),
                    Ok(b"p7\nfcwd\nn/tmp/work\n".to_vec()),
                    Ok(b"7 00:03\n".to_vec()),
                ]),
                start_time_sequences: std::cell::RefCell::new(BTreeMap::from([(
                    7,
                    vec![Err(failure)],
                )])),
                ..FakeIo::default()
            };
            let mut raw =
                collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
            add_elapsed(&io, &mut raw);
            assert_eq!(raw.processes.len(), 1);
            assert_eq!(raw.processes[0].pid, 7);
            assert_eq!(raw.notes.len(), 1);
            assert!(raw.notes[0].starts_with("sysctl identity failed for pid 7 (UnexpectedEof:"));
            assert!(raw.notes[0].contains(message), "{:?}", raw.notes);
            assert!(!raw.notes[0].contains("private-identity-marker"));
        }
    }

    #[test]
    fn darwin_notes_unparseable_enumeration_rows() {
        let io = FakeIo {
            commands: std::cell::RefCell::new(vec![Ok(b"not-a-pid node harmless\n".to_vec())]),
            ..FakeIo::default()
        };
        let raw = collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        assert!(raw.processes.is_empty());
        assert_eq!(
            raw.notes,
            vec!["ps enumeration contained 1 unparseable row"]
        );
    }

    #[test]
    fn darwin_pass1_timeout_and_failure_are_fatal() {
        for (failure, expected) in [
            (CommandFailure::Timeout, "probe: ps enumeration timed out"),
            (
                CommandFailure::Failed("spawn: No such file or directory (os error 2)".to_owned()),
                "probe: ps enumeration failed (spawn: No such file or directory (os error 2))",
            ),
        ] {
            let io = FakeIo {
                commands: std::cell::RefCell::new(vec![Err(failure.clone())]),
                ..FakeIo::default()
            };
            assert_eq!(
                collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap_err(),
                failure
            );
            assert_eq!(darwin_enumeration_error(&failure), expected);
        }
    }

    #[test]
    fn darwin_enumeration_timeout_degrades_like_failure() {
        for (failure, expected) in [
            (CommandFailure::Timeout, "probe: ps enumeration timed out"),
            (
                CommandFailure::Failed("exit status: 1".to_owned()),
                "probe: ps enumeration failed (exit status: 1)",
            ),
        ] {
            let raw = darwin_enumeration_failed_facts(&failure);
            assert_eq!(raw.platform, "macos");
            assert!(raw.processes.is_empty());
            assert_eq!(raw.notes, vec![expected]);
            assert_eq!(raw.collection_failure.as_deref(), Some(expected));
        }
    }

    #[test]
    fn privacy_discards_full_command_buffers() {
        let io = FakeIo {
            commands: std::cell::RefCell::new(vec![
                Ok(b"7 node codex-acp --token SECRETXYZ\n".to_vec()),
                Ok(b"7 1 7 /usr/local/bin/node\n".to_vec()),
                Ok(b"p7\nfcwd\nn/tmp/work\n".to_vec()),
            ]),
            ..FakeIo::default()
        };
        let raw = collect_darwin(&io, 999, Some(&crate::harnesses::catalog().unwrap())).unwrap();
        let report = assemble(
            raw,
            1,
            2,
            "host".into(),
            inspect_base_dir(&SystemIo, Path::new("/missing"), &mut Vec::new()),
        );
        assert_eq!(report.adapter_candidates.len(), 1);
        assert_eq!(report.adapter_candidates[0].pid, 7);
        assert!(
            !serde_json::to_string(&report_value(&report))
                .unwrap()
                .contains("SECRETXYZ")
        );
    }

    #[test]
    fn assembly_groups_fallback_and_preserves_row_parity() {
        let raw = RawFacts {
            platform: "linux",
            pids_scanned: 2,
            pids_env_unreadable: Some(0),
            processes: vec![RawProcess {
                pid: 4,
                start_time: None,
                ppid: Some(1),
                pgid: Some(4),
                token: Some(b"tb2-raw".to_vec()),
                evidence: "environ_exact",
                executable: Some(b"/x/\xff".to_vec()),
                cwd: Some(b"/c/\xff".to_vec()),
                elapsed_s: Some(3),
                harnesses: vec!["codex".to_owned()],
            }],
            notes: Vec::new(),
            collection_failure: None,
        };
        let report = assemble(
            raw,
            10_000,
            7,
            "host".into(),
            inspect_base_dir(
                &SystemIo,
                Path::new("/definitely/missing/tb"),
                &mut Vec::new(),
            ),
        );
        assert_eq!(report.identity_candidates.get("tb2-raw"), Some(&vec![4]));
        assert_eq!(report.marked_candidates[0].started_at_s, Some(7));
        assert_eq!(
            report.marked_candidates[0].executable.as_deref(),
            Some("/x/�")
        );
        assert_eq!(
            report.adapter_candidates[0].lineage_raw,
            report.marked_candidates[0].lineage_raw
        );
    }

    #[test]
    fn base_dir_has_closed_entries_and_root_log_count() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam_probe_{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("state.db-wal"), b"").unwrap();
        fs::write(root.join("state.db-shm"), b"").unwrap();
        fs::write(root.join("adapter-codex:x@y.stderr.log"), b"").unwrap();
        let base = inspect_base_dir(&SystemIo, &root, &mut Vec::new());
        assert_eq!(base.status, "present");
        assert_eq!(base.adapter_stderr_log_count, Some(1));
        assert_eq!(base.entries.state_db, "absent");
        assert_eq!(entries_value(&base.entries).as_object().unwrap().len(), 10);
        fs::remove_dir_all(root).unwrap();

        let unreadable = FakeIo {
            directory_error: Some(io::ErrorKind::PermissionDenied),
            ..FakeIo::default()
        };
        let mut notes = Vec::new();
        let base = inspect_base_dir(&unreadable, Path::new("/opaque"), &mut notes);
        assert_eq!(base.status, "unreadable");
        assert_eq!(base.adapter_stderr_log_count, None);
        assert_eq!(base.entries.adapters, "unreadable");
        assert_eq!(notes.len(), 1);
        assert!(notes[0].starts_with("base directory read_dir failed (PermissionDenied:"));
    }

    #[test]
    fn timeout_notes_are_constant_and_do_not_leak_raw_buffers() {
        let raw = RawFacts {
            platform: "macos",
            pids_scanned: 0,
            pids_env_unreadable: None,
            processes: Vec::new(),
            notes: vec!["lsof timed out".to_owned()],
            collection_failure: None,
        };
        let report = assemble(
            raw,
            1,
            2,
            "host".into(),
            inspect_base_dir(&SystemIo, Path::new("/missing"), &mut Vec::new()),
        );
        let encoded = serde_json::to_string(&report_value(&report)).unwrap();
        assert!(!encoded.contains("SECRETXYZ"));
        assert!(encoded.contains("lsof timed out"));
    }

    #[test]
    fn candidate_json_preserves_keys_absent_from_order_table() {
        let mut row = candidate_value(&Candidate {
            pid: 7,
            ppid: Some(1),
            pgid: Some(7),
            lineage: Some("resident@lab1".to_owned()),
            lineage_raw: Some("tb1-cmVzaWRlbnRAbGFiMQ".to_owned()),
            lineage_raw_b64: Some("dGIxLWNtVnphV1JsYm5SQWJHRmlNUQ==".to_owned()),
            evidence: "environ_exact",
            executable: Some("/usr/local/bin/codex".to_owned()),
            elapsed_s: Some(9),
            started_at_s: Some(11),
            cwd: Some("/srv/tightbeam".to_owned()),
        });
        row.as_object_mut()
            .unwrap()
            .insert("future_diagnostic".to_owned(), Value::from("present"));
        let encoded = pretty_json(&row);
        let decoded: Value = serde_json::from_str(&encoded).unwrap();

        assert_eq!(decoded["future_diagnostic"], "present");
    }

    #[test]
    fn empty_report_schema_content_is_stable() {
        let raw = RawFacts {
            platform: "linux",
            pids_scanned: 0,
            pids_env_unreadable: Some(0),
            processes: Vec::new(),
            notes: Vec::new(),
            collection_failure: None,
        };
        let report = assemble(
            raw,
            1000,
            5,
            "host".into(),
            BaseDir {
                path: "/missing".into(),
                status: "absent",
                entries: entries_with("absent"),
                adapter_stderr_log_count: None,
            },
        );
        let encoded: Value = serde_json::from_str(&report_json(&report, None, None)).unwrap();
        assert_eq!(
            encoded,
            serde_json::from_str::<Value>(
                &r#"{
  "schema": "tightbeam.probe.v1",
  "probed_at_ms": 1000,
  "collection_ms": 5,
  "host": {
    "hostname": "host",
    "platform": "linux",
    "probe_version": "PROBE_VERSION"
  },
  "base_dir": {
    "path": "/missing",
    "status": "absent",
    "entries": {
      "adapters": "absent",
      "assets": "absent",
      "auth": "absent",
      "bin": "absent",
      "gateway.json": "absent",
      "homes": "absent",
      "identity": "absent",
      "staging": "absent",
      "state.db": "absent",
      "work": "absent"
    },
    "adapter_stderr_log_count": null
  },
  "credential_health": {},
  "marked_candidates": [],
  "identity_candidates": {},
  "adapter_candidates": [],
  "epistemics": {
    "census_grade": "accident",
    "absence_means": "possibly_laundered",
    "lineage_is_claim": true,
    "pids_scanned": 0,
    "pids_env_unreadable": 0,
    "platform_limits": [
      "environ is ptrace-gated; other-user and protected processes are unreadable",
      "procfs may hide processes entirely",
      "markers are spoofable env content"
    ],
    "notes": []
  }
}
"#
                .replace("PROBE_VERSION", env!("CARGO_PKG_VERSION"))
            )
            .unwrap()
        );
    }

    #[test]
    fn populated_report_schema_content_is_stable() {
        let raw = RawFacts {
            platform: "linux",
            pids_scanned: 3,
            pids_env_unreadable: Some(1),
            processes: vec![
                RawProcess {
                    pid: 9,
                    start_time: None,
                    ppid: Some(2),
                    pgid: Some(9),
                    token: Some(b"raw\xff".to_vec()),
                    evidence: "env_unreadable",
                    executable: Some(b"/bin/codex".to_vec()),
                    cwd: Some(b"/tmp/codex".to_vec()),
                    elapsed_s: Some(5),
                    harnesses: vec!["codex".to_owned()],
                },
                RawProcess {
                    pid: 4,
                    start_time: None,
                    ppid: Some(1),
                    pgid: Some(4),
                    token: Some(b"tb1-YUBi".to_vec()),
                    evidence: "environ_exact",
                    executable: Some(b"/bin/node".to_vec()),
                    cwd: Some(b"/work".to_vec()),
                    elapsed_s: Some(3),
                    harnesses: vec!["claude".to_owned(), "codex".to_owned()],
                },
            ],
            notes: vec!["ps etime timed out".to_owned()],
            collection_failure: None,
        };
        let report = assemble(
            raw,
            10_000,
            7,
            "lab1".into(),
            BaseDir {
                path: "/srv/tightbeam".into(),
                status: "present",
                entries: entries_with("present"),
                adapter_stderr_log_count: Some(2),
            },
        );
        let encoded: Value = serde_json::from_str(&report_json(&report, None, None)).unwrap();
        assert_eq!(
            encoded,
            serde_json::from_str::<Value>(
                &r#"{
  "schema": "tightbeam.probe.v1",
  "probed_at_ms": 10000,
  "collection_ms": 7,
  "host": {
    "hostname": "lab1",
    "platform": "linux",
    "probe_version": "PROBE_VERSION"
  },
  "base_dir": {
    "path": "/srv/tightbeam",
    "status": "present",
    "entries": {
      "adapters": "present",
      "assets": "present",
      "auth": "present",
      "bin": "present",
      "gateway.json": "present",
      "homes": "present",
      "identity": "present",
      "staging": "present",
      "state.db": "present",
      "work": "present"
    },
    "adapter_stderr_log_count": 2
  },
  "credential_health": {},
  "marked_candidates": [
    {
      "pid": 4,
      "ppid": 1,
      "pgid": 4,
      "lineage": "a@b",
      "lineage_raw_b64": "dGIxLVlVQmk=",
      "evidence": "environ_exact",
      "executable": "/bin/node",
      "elapsed_s": 3,
      "started_at_s": 7,
      "cwd": "/work"
    },
    {
      "pid": 9,
      "ppid": 2,
      "pgid": 9,
      "lineage": null,
      "lineage_raw_b64": "cmF3/w==",
      "evidence": "env_unreadable",
      "executable": "/bin/codex",
      "elapsed_s": 5,
      "started_at_s": 5,
      "cwd": "/tmp/codex"
    }
  ],
  "identity_candidates": {
    "a@b": [
      4
    ],
    "raw�": [
      9
    ]
  },
  "adapter_candidates": [
    {
      "pid": 4,
      "harness": "claude",
      "ppid": 1,
      "pgid": 4,
      "lineage": "a@b",
      "lineage_raw_b64": "dGIxLVlVQmk=",
      "evidence": "environ_exact",
      "executable": "/bin/node",
      "elapsed_s": 3,
      "started_at_s": 7,
      "cwd": "/work"
    },
    {
      "pid": 4,
      "harness": "codex",
      "ppid": 1,
      "pgid": 4,
      "lineage": "a@b",
      "lineage_raw_b64": "dGIxLVlVQmk=",
      "evidence": "environ_exact",
      "executable": "/bin/node",
      "elapsed_s": 3,
      "started_at_s": 7,
      "cwd": "/work"
    },
    {
      "pid": 9,
      "harness": "codex",
      "ppid": 2,
      "pgid": 9,
      "lineage": null,
      "lineage_raw_b64": "cmF3/w==",
      "evidence": "env_unreadable",
      "executable": "/bin/codex",
      "elapsed_s": 5,
      "started_at_s": 5,
      "cwd": "/tmp/codex"
    }
  ],
  "epistemics": {
    "census_grade": "accident",
    "absence_means": "possibly_laundered",
    "lineage_is_claim": true,
    "pids_scanned": 3,
    "pids_env_unreadable": 1,
    "platform_limits": [
      "environ is ptrace-gated; other-user and protected processes are unreadable",
      "procfs may hide processes entirely",
      "markers are spoofable env content"
    ],
    "notes": [
      "ps etime timed out"
    ]
  }
}
"#
                .replace("PROBE_VERSION", env!("CARGO_PKG_VERSION"))
            )
            .unwrap()
        );
    }
}
