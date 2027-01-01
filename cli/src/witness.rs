//! `tightbeam run --witness`: a supervised, noninteractive command run.
//!
//! Two halves meet on one private rendezvous socket on the session's host:
//!
//! * The caller (`run --witness -- program args…`) asks the gateway to admit
//!   the run, then hands the supervisor its own stdout, stderr and working
//!   directory descriptors and its environment. Output therefore still goes
//!   to the invoking terminal and never travels through the gateway.
//! * The supervisor (`command-exec --witness`) is started by the gateway on
//!   its own launch channel. It takes the argv only from the gateway's
//!   manifest, runs the child with its own pipes, measures what it saw and
//!   reports JSON frames on that channel's stdout. Those frames are the only
//!   measurements the gateway records.

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::ffi::{CString, OsString};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::time::{Duration, Instant};

const ARGV_ENCODING: &[u8] = b"tightbeam-argv-v1\0";
/// The caller and supervisor attach within this time or the run does not start.
const ATTACH_TIMEOUT: Duration = Duration::from_secs(60);
const CHUNK: usize = 64 * 1024;
/// How long the caller waits for the gateway to confirm the recorded exit.
const ACK_TIMEOUT: Duration = Duration::from_secs(10);

/// Exit status when the command did not run (refused, or affirmed not started).
pub const NOT_RUN: i32 = 125;
/// Exit status when no trustworthy result is known.
pub const UNKNOWN: i32 = 124;

/// The same entry as `tightbeam help run`.
fn help() -> String {
    crate::args::render_command_help(None, "run").unwrap_or_default()
}

/// The canonical argv digest the gateway also computes.
pub fn argv_sha256(argv: &[Vec<u8>]) -> String {
    let mut hash = Sha256::new();
    hash.update(ARGV_ENCODING);
    hash.update((argv.len() as u64).to_be_bytes());
    for arg in argv {
        hash.update((arg.len() as u64).to_be_bytes());
        hash.update(arg);
    }
    format!("{:x}", hash.finalize())
}

// ---------------------------------------------------------------------------
// Caller: `tightbeam run --witness …`
// ---------------------------------------------------------------------------

struct RunArgs {
    witness: bool,
    assignment: Option<String>,
    step: Option<String>,
    key: Option<String>,
    receipt: Option<String>,
    argv: Vec<Vec<u8>>,
}

fn usage() -> String {
    format!("usage:\n{}", help())
}

fn parse(args: &[OsString]) -> Result<Option<RunArgs>, String> {
    let mut parsed = RunArgs {
        witness: false,
        assignment: None,
        step: None,
        key: None,
        receipt: None,
        argv: Vec::new(),
    };
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].to_str().ok_or_else(usage)?;
        index += 1;
        match arg {
            "--help" | "-h" => return Ok(None),
            "--witness" => parsed.witness = true,
            "--assignment" => parsed.assignment = Some(value(args, &mut index, "assignment")?),
            "--step" => parsed.step = Some(value(args, &mut index, "step")?),
            "--key" => parsed.key = Some(value(args, &mut index, "key")?),
            "--receipt" => parsed.receipt = Some(value(args, &mut index, "receipt")?),
            "--" => {
                parsed.argv = args[index..]
                    .iter()
                    .map(|arg| arg.clone().into_vec())
                    .collect();
                break;
            }
            _ => return Err(format!("unknown option {arg}\n{}", usage())),
        }
    }
    if !parsed.witness {
        return Err(format!("run requires --witness\n{}", usage()));
    }
    match (&parsed.receipt, parsed.argv.is_empty()) {
        (Some(_), true)
            if parsed.assignment.is_none() && parsed.step.is_none() && parsed.key.is_none() => {}
        (None, false) => {
            if parsed.argv[0].is_empty() {
                return Err(format!("the program name cannot be empty\n{}", usage()));
            }
        }
        _ => return Err(usage()),
    }
    Ok(Some(parsed))
}

fn value(args: &[OsString], index: &mut usize, name: &str) -> Result<String, String> {
    let value = args
        .get(*index)
        .and_then(|value| value.to_str())
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("--{name} requires a value\n{}", usage()))?;
    *index += 1;
    Ok(value.to_owned())
}

pub fn run_command(args: &[OsString]) -> Result<i32, String> {
    let Some(args) = parse(args)? else {
        println!("{}", help());
        return Ok(0);
    };
    if let Some(execution) = args.receipt {
        let receipt = gateway(
            "run-witness-receipt",
            vec![("executionId".into(), Value::String(execution))],
        )?;
        println!(
            "{}",
            serde_json::to_string_pretty(&receipt).map_err(|error| error.to_string())?
        );
        return Ok(0);
    }

    let rendezvous = Rendezvous::create()?;
    let cwd = std::env::current_dir()
        .map_err(|error| format!("the current directory could not be read: {error}"))?;
    let key = match args.key {
        Some(key) => key,
        None => random_key()?,
    };
    let mut params = vec![
        (
            "argv".to_owned(),
            Value::Array(
                args.argv
                    .iter()
                    .map(|arg| Value::String(BASE64.encode(arg)))
                    .collect(),
            ),
        ),
        (
            "cwd".to_owned(),
            Value::String(cwd.to_string_lossy().into_owned()),
        ),
        (
            "rendezvous".to_owned(),
            Value::String(rendezvous.socket.to_string_lossy().into_owned()),
        ),
        ("idempotencyKey".to_owned(), Value::String(key)),
    ];
    if let Some(assignment) = args.assignment {
        params.push(("assignmentId".into(), Value::String(assignment)));
    }
    if let Some(step) = args.step {
        params.push(("stepId".into(), Value::String(step)));
    }

    let admitted = match gateway("run-witness", params) {
        Ok(admitted) => admitted,
        Err(error) => {
            eprintln!("{error}");
            return Ok(NOT_RUN);
        }
    };
    let execution = admitted["executionId"]
        .as_str()
        .ok_or("the gateway admitted the run without an execution ID")?
        .to_owned();

    if admitted["replayed"].as_bool() == Some(true) {
        eprintln!(
            "tightbeam: execution {execution} already exists for this key (state {}); it was not run again and its output is not replayed",
            admitted["state"].as_str().unwrap_or("unknown")
        );
        return Ok(status_from_receipt(&admitted));
    }

    let status = match attend(&rendezvous, &execution) {
        Ok(status) => status,
        Err(error) => {
            eprintln!("tightbeam: {error}");
            UNKNOWN
        }
    };
    eprintln!(
        "tightbeam: witnessed execution {execution}; read it with: tightbeam run --witness --receipt {execution}"
    );
    Ok(status)
}

fn gateway(verb: &str, params: Vec<(String, Value)>) -> Result<Value, String> {
    let request = crate::dispatch::build_request(&crate::args::Command::Described {
        identity: crate::args::Identity::Session,
        verb: verb.to_owned(),
        params,
    })?;
    let value = crate::dispatch::send(&request)?.ok_or("the gateway returned no result")?;
    Ok(value.get("result").cloned().unwrap_or(value))
}

fn status_from_receipt(receipt: &Value) -> i32 {
    let measured = &receipt["measured"];
    match receipt["state"].as_str() {
        Some("finished") => match (measured["exitCode"].as_i64(), measured["signal"].as_i64()) {
            (Some(code), _) => code as i32,
            (None, Some(signal)) => 128 + signal as i32,
            _ => UNKNOWN,
        },
        Some("not_started") => NOT_RUN,
        _ => UNKNOWN,
    }
}

/// Wait for the supervisor, hand it this process's terminal, directory and
/// environment, then follow its start and exit reports.
fn attend(rendezvous: &Rendezvous, execution: &str) -> Result<i32, String> {
    let mut stream = rendezvous.accept()?;
    stream
        .set_read_timeout(Some(ATTACH_TIMEOUT))
        .map_err(|error| error.to_string())?;
    let mut reader = BufReader::new(
        stream
            .try_clone()
            .map_err(|error| format!("the supervisor connection failed: {error}"))?,
    );
    let hello = read_json_line(&mut reader)?.ok_or("the supervisor closed before attaching")?;
    if hello["executionId"].as_str() != Some(execution) {
        return Err("a supervisor for another execution connected; nothing was run".into());
    }

    let cwd = open_directory(b".")?;
    let env = std::env::vars_os()
        .map(|(name, value)| {
            let mut entry = name.into_vec();
            entry.push(b'=');
            entry.extend(value.into_vec());
            Value::String(BASE64.encode(entry))
        })
        .collect::<Vec<_>>();
    let payload = serde_json::to_vec(&json!({"env": env})).map_err(|error| error.to_string())?;
    let mut framed = (payload.len() as u32).to_be_bytes().to_vec();
    framed.extend(payload);
    send_with_fds(
        &stream,
        &framed[..1],
        &[libc::STDOUT_FILENO, libc::STDERR_FILENO, cwd.as_raw_fd()],
    )?;
    stream
        .write_all(&framed[1..])
        .map_err(|error| format!("the supervisor did not receive the environment: {error}"))?;
    drop(cwd);

    // The command may run for a long time; only the attach was bounded.
    stream
        .set_read_timeout(None)
        .map_err(|error| error.to_string())?;
    loop {
        let Some(report) = read_json_line(&mut reader)? else {
            return Err(
                "the supervisor connection ended before an exit was reported; no trustworthy result is known here"
                    .into(),
            );
        };
        match report["state"].as_str() {
            Some("not_started") => {
                eprintln!(
                    "tightbeam: the command did not start: {}",
                    report["error"].as_str().unwrap_or("no reason given")
                );
                return Ok(NOT_RUN);
            }
            Some("exited") => {
                if report["recorded"].as_bool() != Some(true) {
                    eprintln!(
                        "tightbeam: the gateway has not confirmed it recorded this result; the receipt may stay unknown"
                    );
                }
                return Ok(
                    match (report["exitCode"].as_i64(), report["signal"].as_i64()) {
                        (Some(code), _) => code as i32,
                        (None, Some(signal)) => 128 + signal as i32,
                        _ => UNKNOWN,
                    },
                );
            }
            _ => {}
        }
    }
}

struct Rendezvous {
    dir: PathBuf,
    socket: PathBuf,
    listener: UnixListener,
}

impl Rendezvous {
    fn create() -> Result<Self, String> {
        let base = std::env::temp_dir();
        let base = if base.as_os_str().len() > 60 {
            PathBuf::from("/tmp")
        } else {
            base
        };
        let template = base.join("tbw-XXXXXX");
        let mut bytes = CString::new(template.as_os_str().as_bytes())
            .map_err(|_| "temporary directory contains NUL")?
            .into_bytes_with_nul();
        if unsafe { libc::mkdtemp(bytes.as_mut_ptr().cast()) }.is_null() {
            return Err(format!(
                "a private rendezvous directory could not be created: {}",
                std::io::Error::last_os_error()
            ));
        }
        bytes.pop();
        let dir = PathBuf::from(OsString::from_vec(bytes));
        let socket = dir.join("s");
        let listener = UnixListener::bind(&socket)
            .map_err(|error| format!("the rendezvous socket could not be opened: {error}"))?;
        Ok(Self {
            dir,
            socket,
            listener,
        })
    }

    fn accept(&self) -> Result<UnixStream, String> {
        let mut poll = libc::pollfd {
            fd: self.listener.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let ready = unsafe { libc::poll(&mut poll, 1, ATTACH_TIMEOUT.as_millis() as libc::c_int) };
        if ready <= 0 {
            return Err(
                "the supervisor did not attach; the gateway's receipt says whether the command ran"
                    .into(),
            );
        }
        let (stream, _) = self
            .listener
            .accept()
            .map_err(|error| format!("the supervisor could not attach: {error}"))?;
        let _ = std::fs::remove_file(&self.socket);
        Ok(stream)
    }
}

impl Drop for Rendezvous {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.socket);
        let _ = std::fs::remove_dir(&self.dir);
    }
}

fn random_key() -> Result<String, String> {
    let mut bytes = [0_u8; 16];
    File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .map_err(|error| format!("a request key could not be generated: {error}"))?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

// ---------------------------------------------------------------------------
// Supervisor: `tightbeam command-exec --witness`, started by the gateway
// ---------------------------------------------------------------------------

struct Launch {
    execution_id: String,
    argv: Vec<Vec<u8>>,
    argv_sha256: String,
}

/// Frames for the gateway go to this process's stdout, the launch channel.
fn frame(execution_id: &str, kind: &str, mut fields: Value) {
    fields["executionId"] = Value::String(execution_id.to_owned());
    fields["frame"] = Value::String(kind.to_owned());
    let mut out = std::io::stdout().lock();
    // A closed channel only means the gateway can no longer record; the
    // command's own run is unaffected.
    let _ = writeln!(out, "{fields}").and_then(|_| out.flush());
}

fn tell(caller: &mut UnixStream, value: Value) {
    let _ = writeln!(caller, "{value}");
}

pub fn supervise() -> Result<i32, String> {
    let mut line = String::new();
    std::io::stdin()
        .lock()
        .read_line(&mut line)
        .map_err(|error| format!("the launch manifest could not be read: {error}"))?;
    let manifest: Value = serde_json::from_str(&line)
        .map_err(|error| format!("the launch manifest is invalid JSON: {error}"))?;
    let execution_id = manifest["executionId"]
        .as_str()
        .filter(|id| !id.is_empty())
        .ok_or("the launch manifest lacks executionId")?
        .to_owned();

    match prepare(&manifest, &execution_id) {
        Ok((launch, rendezvous)) => run_supervised(launch, rendezvous),
        Err(error) => {
            frame(&execution_id, "not_started", json!({"error": error}));
            Ok(0)
        }
    }
}

fn prepare(manifest: &Value, execution_id: &str) -> Result<(Launch, String), String> {
    let pinned = manifest["host"].as_str().unwrap_or_default();
    let actual = crate::command_execution::current_host()?;
    if pinned != actual {
        return Err(format!(
            "the launch is pinned to host {pinned}, not {actual}"
        ));
    }
    let argv = manifest["argv"]
        .as_array()
        .ok_or("the launch manifest lacks argv")?
        .iter()
        .map(|arg| {
            arg.as_str()
                .and_then(|arg| BASE64.decode(arg).ok())
                .ok_or_else(|| "the launch argv is not base64".to_string())
        })
        .collect::<Result<Vec<_>, _>>()?;
    if argv.first().is_none_or(|program| program.is_empty())
        || argv.iter().any(|arg| arg.contains(&0))
    {
        return Err("the launch argv needs a program name and no NUL bytes".into());
    }
    let argv_sha256 = argv_sha256(&argv);
    if manifest["argvSha256"].as_str() != Some(argv_sha256.as_str()) {
        return Err("the launch argv does not match its authorized digest".into());
    }
    let rendezvous = manifest["rendezvous"]
        .as_str()
        .filter(|path| !path.is_empty())
        .ok_or("the launch manifest lacks the caller's rendezvous")?
        .to_owned();
    Ok((
        Launch {
            execution_id: execution_id.to_owned(),
            argv,
            argv_sha256,
        },
        rendezvous,
    ))
}

struct Attached {
    caller: UnixStream,
    stdout: OwnedFd,
    stderr: OwnedFd,
    cwd: OwnedFd,
    env: Vec<Vec<u8>>,
}

fn attach(launch: &Launch, rendezvous: &str) -> Result<Attached, String> {
    let mut caller = UnixStream::connect(rendezvous)
        .map_err(|error| format!("the caller's rendezvous is unavailable: {error}"))?;
    caller
        .set_read_timeout(Some(ATTACH_TIMEOUT))
        .map_err(|error| error.to_string())?;
    writeln!(caller, "{}", json!({"executionId": launch.execution_id}))
        .map_err(|error| format!("the caller did not accept the attach: {error}"))?;
    let (first, fds) = receive_with_fds(&caller, 3)?;
    let [stdout, stderr, cwd]: [OwnedFd; 3] = fds
        .try_into()
        .map_err(|_| "the caller did not pass its terminal and directory")?;
    let mut length = [0_u8; 4];
    length[0] = first;
    caller
        .read_exact(&mut length[1..])
        .map_err(|error| format!("the caller's environment could not be read: {error}"))?;
    let mut payload = vec![0_u8; u32::from_be_bytes(length) as usize];
    caller
        .read_exact(&mut payload)
        .map_err(|error| format!("the caller's environment could not be read: {error}"))?;
    let payload: Value = serde_json::from_slice(&payload)
        .map_err(|error| format!("the caller's environment is invalid: {error}"))?;
    let env = payload["env"]
        .as_array()
        .ok_or("the caller's environment is missing")?
        .iter()
        .map(|entry| {
            entry
                .as_str()
                .and_then(|entry| BASE64.decode(entry).ok())
                .filter(|entry| !entry.contains(&0))
                .ok_or_else(|| "the caller's environment is invalid".to_string())
        })
        .collect::<Result<Vec<_>, _>>()?;
    caller
        .set_read_timeout(None)
        .map_err(|error| error.to_string())?;
    Ok(Attached {
        caller,
        stdout,
        stderr,
        cwd,
        env,
    })
}

fn not_started(launch: &Launch, caller: &mut UnixStream, error: String) -> Result<i32, String> {
    tell(caller, json!({"state": "not_started", "error": error}));
    frame(&launch.execution_id, "not_started", json!({"error": error}));
    Ok(0)
}

fn run_supervised(launch: Launch, rendezvous: String) -> Result<i32, String> {
    // Leave the gateway's process group so a signal meant for it does not
    // reach the command. Already a group leader is fine.
    unsafe { libc::setsid() };
    frame(
        &launch.execution_id,
        "launcher",
        json!({"osPid": unsafe { libc::getpid() }, "processGroupId": unsafe { libc::getpgrp() }}),
    );

    let mut attached = match attach(&launch, &rendezvous) {
        Ok(attached) => attached,
        Err(error) => {
            frame(&launch.execution_id, "not_started", json!({"error": error}));
            return Ok(0);
        }
    };
    let cwd = match directory_path(attached.cwd.as_raw_fd()) {
        Ok(cwd) => cwd,
        Err(error) => return not_started(&launch, &mut attached.caller, error),
    };
    let exec = match ExecPlan::new(&launch.argv, &attached.env) {
        Ok(exec) => exec,
        Err(error) => return not_started(&launch, &mut attached.caller, error),
    };
    // git reports its own children's exits to this process.
    crate::child_process::reset_sigchld_before_spawn();
    let tree_before = crate::witness_tree::observe(attached.cwd.as_raw_fd(), &attached.env);
    let pipes = (pipe_cloexec(), pipe_cloexec(), pipe_cloexec());
    let ((out_read, out_write), (err_read, err_write), (exec_read, exec_write)) = match pipes {
        (Ok(out), Ok(err), Ok(exec)) => (out, err, exec),
        (Err(error), _, _) | (_, Err(error), _) | (_, _, Err(error)) => {
            return not_started(&launch, &mut attached.caller, error);
        }
    };

    crate::child_process::reset_sigchld_before_spawn();
    let child = unsafe { libc::fork() };
    if child == -1 {
        let error = format!(
            "the command could not fork: {}",
            std::io::Error::last_os_error()
        );
        return not_started(&launch, &mut attached.caller, error);
    }
    if child == 0 {
        drop(out_read);
        drop(err_read);
        drop(exec_read);
        exec_child(
            &exec,
            attached.cwd.as_raw_fd(),
            out_write,
            err_write,
            exec_write,
        );
    }
    drop(out_write);
    drop(err_write);
    drop(exec_write);

    let mut exec_error = String::new();
    let _ = File::from(exec_read).read_to_string(&mut exec_error);
    if !exec_error.is_empty() {
        let _ = wait(child, 0);
        return not_started(&launch, &mut attached.caller, exec_error);
    }

    frame(
        &launch.execution_id,
        "started",
        json!({
            "osPid": child,
            "argv": {"count": launch.argv.len(), "sha256": launch.argv_sha256},
            "cwd": cwd,
            "workingTree": tree_before
        }),
    );
    tell(&mut attached.caller, json!({"state": "started"}));

    let mut streams = [
        Capture::new(out_read, attached.stdout),
        Capture::new(err_read, attached.stderr),
    ];
    let mut caller_open = true;
    let mut terminated = false;
    let mut status = None;
    loop {
        if status.is_none() {
            status = wait(child, libc::WNOHANG);
            if let Some(status) = status {
                // Output the child wrote before exiting is already in its
                // pipes; read what is ready so it is not reported as partial.
                drain_ready(&mut streams);
                let (exit_code, signal) = decode_status(status);
                let tree_after =
                    crate::witness_tree::observe(attached.cwd.as_raw_fd(), &attached.env);
                frame(
                    &launch.execution_id,
                    "exit",
                    json!({
                        "exitCode": exit_code,
                        "signal": signal,
                        "streams": {"stdout": streams[0].report(), "stderr": streams[1].report()},
                        "workingTree": tree_after
                    }),
                );
                if caller_open {
                    let recorded = gateway_acknowledged(&launch.execution_id);
                    tell(
                        &mut attached.caller,
                        json!({"state": "exited", "exitCode": exit_code, "signal": signal, "recorded": recorded}),
                    );
                }
                if streams.iter().all(Capture::closed) {
                    return Ok(0);
                }
            }
        }
        if status.is_some() && streams.iter().all(Capture::closed) {
            frame(
                &launch.execution_id,
                "streams",
                json!({"streams": {"stdout": streams[0].report(), "stderr": streams[1].report()}}),
            );
            return Ok(0);
        }

        let mut polls = streams
            .iter()
            .map(|stream| libc::pollfd {
                fd: stream.source_fd(),
                events: libc::POLLIN,
                revents: 0,
            })
            .collect::<Vec<_>>();
        if caller_open && status.is_none() {
            polls.push(libc::pollfd {
                fd: attached.caller.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            });
        }
        let ready = unsafe { libc::poll(polls.as_mut_ptr(), polls.len() as libc::nfds_t, 50) };
        if ready < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() != std::io::ErrorKind::Interrupted {
                return Err(format!(
                    "the command's streams could not be polled: {error}"
                ));
            }
            continue;
        }
        for (index, poll) in polls.iter().enumerate() {
            if poll.revents == 0 {
                continue;
            }
            if index < streams.len() {
                streams[index].pump();
            } else {
                // The caller ends only by going away. Its command goes with
                // it, as a foreground command does.
                let mut byte = [0_u8; 1];
                if matches!(attached.caller.read(&mut byte), Ok(0) | Err(_)) {
                    caller_open = false;
                    if !terminated {
                        terminated = true;
                        unsafe { libc::kill(-child, libc::SIGTERM) };
                    }
                }
            }
        }
    }
}

/// Wait briefly for the gateway to confirm it committed the exit frame.
fn gateway_acknowledged(execution_id: &str) -> bool {
    let mut poll = libc::pollfd {
        fd: libc::STDIN_FILENO,
        events: libc::POLLIN,
        revents: 0,
    };
    let deadline = Instant::now() + ACK_TIMEOUT;
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return false;
        }
        let ready = unsafe { libc::poll(&mut poll, 1, left.as_millis() as libc::c_int) };
        if ready < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        if ready <= 0 {
            return false;
        }
        let mut line = String::new();
        return match std::io::stdin().lock().read_line(&mut line) {
            Ok(0) | Err(_) => false,
            Ok(_) => serde_json::from_str::<Value>(&line).is_ok_and(|ack| {
                ack["executionId"].as_str() == Some(execution_id) && ack["ack"] == "exit"
            }),
        };
    }
}

fn drain_ready(streams: &mut [Capture]) {
    loop {
        let mut polls = streams
            .iter()
            .map(|stream| libc::pollfd {
                fd: stream.source_fd(),
                events: libc::POLLIN,
                revents: 0,
            })
            .collect::<Vec<_>>();
        let ready = unsafe { libc::poll(polls.as_mut_ptr(), polls.len() as libc::nfds_t, 0) };
        if ready <= 0 {
            return;
        }
        for (stream, poll) in streams.iter_mut().zip(polls.iter()) {
            if poll.revents != 0 {
                stream.pump();
            }
        }
    }
}

/// One output stream: read from the command's pipe, hash and count it, and
/// copy it to the caller's terminal descriptor.
struct Capture {
    source: Option<File>,
    sink: Option<File>,
    hash: Sha256,
    bytes: u64,
}

impl Capture {
    fn new(source: OwnedFd, sink: OwnedFd) -> Self {
        Self {
            source: Some(File::from(source)),
            sink: Some(File::from(sink)),
            hash: Sha256::new(),
            bytes: 0,
        }
    }

    // A closed stream polls a negative descriptor, which poll ignores.
    fn source_fd(&self) -> RawFd {
        self.source.as_ref().map_or(-1, AsRawFd::as_raw_fd)
    }

    fn closed(&self) -> bool {
        self.source.is_none()
    }

    fn pump(&mut self) {
        let Some(source) = self.source.as_mut() else {
            return;
        };
        let mut buffer = [0_u8; CHUNK];
        match source.read(&mut buffer) {
            Ok(0) => self.source = None,
            Ok(count) => {
                self.bytes += count as u64;
                self.hash.update(&buffer[..count]);
                // A terminal that went away stops receiving output; the
                // measurement continues.
                if let Some(sink) = self.sink.as_mut()
                    && sink.write_all(&buffer[..count]).is_err()
                {
                    self.sink = None;
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => self.source = None,
        }
    }

    fn report(&self) -> Value {
        if self.source.is_none() {
            json!({"state": "complete", "bytes": self.bytes, "sha256": format!("{:x}", self.hash.clone().finalize())})
        } else {
            json!({"state": "partial", "bytes": self.bytes, "sha256": null})
        }
    }
}

/// Everything the child needs, built before fork.
struct ExecPlan {
    candidates: Vec<CString>,
    argv: Vec<CString>,
    env: Vec<CString>,
}

impl ExecPlan {
    fn new(argv: &[Vec<u8>], env: &[Vec<u8>]) -> Result<Self, String> {
        let cstring = |bytes: &[u8]| {
            CString::new(bytes.to_vec()).map_err(|_| "the command contains NUL".to_string())
        };
        let program = &argv[0];
        let candidates = if program.contains(&b'/') {
            vec![cstring(program)?]
        } else {
            let path = env
                .iter()
                .find_map(|entry| entry.strip_prefix(b"PATH="))
                .unwrap_or(b"/usr/bin:/bin");
            path.split(|byte| *byte == b':')
                .map(|dir| {
                    let mut candidate = if dir.is_empty() {
                        b".".to_vec()
                    } else {
                        dir.to_vec()
                    };
                    candidate.push(b'/');
                    candidate.extend_from_slice(program);
                    cstring(&candidate)
                })
                .collect::<Result<Vec<_>, _>>()?
        };
        Ok(Self {
            candidates,
            argv: argv
                .iter()
                .map(|arg| cstring(arg))
                .collect::<Result<_, _>>()?,
            env: env
                .iter()
                .map(|entry| cstring(entry))
                .collect::<Result<_, _>>()?,
        })
    }
}

fn exec_child(plan: &ExecPlan, cwd: RawFd, stdout: OwnedFd, stderr: OwnedFd, report: OwnedFd) -> ! {
    let failure = (|| -> String {
        unsafe {
            libc::setpgid(0, 0);
            if libc::fchdir(cwd) == -1 {
                return format!(
                    "the directory could not be entered: {}",
                    std::io::Error::last_os_error()
                );
            }
            libc::signal(libc::SIGPIPE, libc::SIG_DFL);
            let mut empty: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut empty);
            libc::sigprocmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());
            let null = libc::open(c"/dev/null".as_ptr(), libc::O_RDONLY);
            if null == -1
                || libc::dup2(null, libc::STDIN_FILENO) == -1
                || libc::dup2(stdout.as_raw_fd(), libc::STDOUT_FILENO) == -1
                || libc::dup2(stderr.as_raw_fd(), libc::STDERR_FILENO) == -1
            {
                return format!(
                    "the command's streams could not be attached: {}",
                    std::io::Error::last_os_error()
                );
            }
        }
        let mut argv = plan.argv.iter().map(|arg| arg.as_ptr()).collect::<Vec<_>>();
        argv.push(std::ptr::null());
        let mut env = plan
            .env
            .iter()
            .map(|entry| entry.as_ptr())
            .collect::<Vec<_>>();
        env.push(std::ptr::null());
        let mut last = std::io::Error::from_raw_os_error(libc::ENOENT);
        for candidate in &plan.candidates {
            unsafe { libc::execve(candidate.as_ptr(), argv.as_ptr(), env.as_ptr()) };
            last = std::io::Error::last_os_error();
            if !matches!(
                last.raw_os_error(),
                Some(libc::ENOENT) | Some(libc::ENOTDIR) | Some(libc::EACCES)
            ) {
                break;
            }
        }
        format!("exec failed: {last}")
    })();
    let _ = File::from(report).write_all(failure.as_bytes());
    unsafe { libc::_exit(127) }
}

fn wait(child: libc::pid_t, flags: libc::c_int) -> Option<libc::c_int> {
    let mut status = 0;
    loop {
        let waited = unsafe { libc::waitpid(child, &mut status, flags) };
        if waited == child {
            return Some(status);
        }
        if waited == 0 {
            return None;
        }
        if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            return None;
        }
    }
}

fn decode_status(status: libc::c_int) -> (Option<i32>, Option<i32>) {
    if libc::WIFEXITED(status) {
        (Some(libc::WEXITSTATUS(status)), None)
    } else if libc::WIFSIGNALED(status) {
        (None, Some(libc::WTERMSIG(status)))
    } else {
        (None, None)
    }
}

// ---------------------------------------------------------------------------
// Descriptor plumbing
// ---------------------------------------------------------------------------

fn pipe_cloexec() -> Result<(OwnedFd, OwnedFd), String> {
    let mut ends = [0; 2];
    if unsafe { libc::pipe(ends.as_mut_ptr()) } == -1 {
        return Err(format!(
            "a pipe could not be created: {}",
            std::io::Error::last_os_error()
        ));
    }
    let ends = unsafe { (OwnedFd::from_raw_fd(ends[0]), OwnedFd::from_raw_fd(ends[1])) };
    for fd in [ends.0.as_raw_fd(), ends.1.as_raw_fd()] {
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } == -1 {
            return Err(format!(
                "close-on-exec could not be set: {}",
                std::io::Error::last_os_error()
            ));
        }
    }
    Ok(ends)
}

fn open_directory(path: &[u8]) -> Result<OwnedFd, String> {
    let path = CString::new(path).map_err(|_| "directory contains NUL")?;
    let fd = unsafe {
        libc::open(
            path.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if fd == -1 {
        return Err(format!(
            "the current directory could not be opened: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// The kernel's name for the directory the command will run in.
fn directory_path(fd: RawFd) -> Result<String, String> {
    #[cfg(target_os = "linux")]
    {
        std::fs::read_link(format!("/proc/self/fd/{fd}"))
            .map(|path| path.to_string_lossy().into_owned())
            .map_err(|error| format!("the directory could not be identified: {error}"))
    }
    #[cfg(target_os = "macos")]
    {
        let mut buffer = vec![0_u8; libc::PATH_MAX as usize];
        if unsafe { libc::fcntl(fd, libc::F_GETPATH, buffer.as_mut_ptr()) } == -1 {
            return Err(format!(
                "the directory could not be identified: {}",
                std::io::Error::last_os_error()
            ));
        }
        let end = buffer
            .iter()
            .position(|byte| *byte == 0)
            .unwrap_or(buffer.len());
        Ok(String::from_utf8_lossy(&buffer[..end]).into_owned())
    }
}

fn send_with_fds(stream: &UnixStream, data: &[u8], fds: &[RawFd]) -> Result<(), String> {
    let fd_bytes = std::mem::size_of_val(fds) as libc::c_uint;
    let space = unsafe { libc::CMSG_SPACE(fd_bytes) } as usize;
    let mut control = vec![0_u8; space];
    let mut iov = libc::iovec {
        iov_base: data.as_ptr() as *mut libc::c_void,
        iov_len: data.len(),
    };
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &mut iov;
    message.msg_iovlen = 1;
    message.msg_control = control.as_mut_ptr().cast();
    message.msg_controllen = space as _;
    unsafe {
        let header = libc::CMSG_FIRSTHDR(&message);
        (*header).cmsg_level = libc::SOL_SOCKET;
        (*header).cmsg_type = libc::SCM_RIGHTS;
        (*header).cmsg_len = libc::CMSG_LEN(fd_bytes) as _;
        std::ptr::copy_nonoverlapping(
            fds.as_ptr().cast::<u8>(),
            libc::CMSG_DATA(header),
            fd_bytes as usize,
        );
    }
    if unsafe { libc::sendmsg(stream.as_raw_fd(), &message, 0) } != data.len() as isize {
        return Err(format!(
            "the terminal could not be handed to the supervisor: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

fn receive_with_fds(stream: &UnixStream, count: usize) -> Result<(u8, Vec<OwnedFd>), String> {
    let fd_bytes = (count * std::mem::size_of::<RawFd>()) as libc::c_uint;
    let space = unsafe { libc::CMSG_SPACE(fd_bytes) } as usize;
    let mut control = vec![0_u8; space];
    let mut byte = [0_u8; 1];
    let mut iov = libc::iovec {
        iov_base: byte.as_mut_ptr().cast(),
        iov_len: 1,
    };
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &mut iov;
    message.msg_iovlen = 1;
    message.msg_control = control.as_mut_ptr().cast();
    message.msg_controllen = space as _;
    let received = unsafe { libc::recvmsg(stream.as_raw_fd(), &mut message, 0) };
    if received != 1 {
        return Err(format!(
            "the caller did not hand over its terminal: {}",
            if received == 0 {
                "connection closed".to_string()
            } else {
                std::io::Error::last_os_error().to_string()
            }
        ));
    }
    let mut fds = Vec::new();
    unsafe {
        let mut header = libc::CMSG_FIRSTHDR(&message);
        while !header.is_null() {
            if (*header).cmsg_level == libc::SOL_SOCKET && (*header).cmsg_type == libc::SCM_RIGHTS {
                let length = (*header).cmsg_len as usize - libc::CMSG_LEN(0) as usize;
                let data = libc::CMSG_DATA(header).cast::<RawFd>();
                for index in 0..length / std::mem::size_of::<RawFd>() {
                    let fd = std::ptr::read_unaligned(data.add(index));
                    libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
                    fds.push(OwnedFd::from_raw_fd(fd));
                }
            }
            header = libc::CMSG_NXTHDR(&message, header);
        }
    }
    if message.msg_flags & libc::MSG_CTRUNC != 0 {
        return Err("the caller passed more descriptors than expected".into());
    }
    Ok((byte[0], fds))
}

fn read_json_line(reader: &mut impl BufRead) -> Result<Option<Value>, String> {
    let mut line = String::new();
    match reader.read_line(&mut line) {
        Ok(0) => Ok(None),
        Ok(_) => serde_json::from_str(&line)
            .map(Some)
            .map_err(|error| format!("the supervisor sent an invalid report: {error}")),
        Err(error) => Err(format!("the supervisor connection failed: {error}")),
    }
}
