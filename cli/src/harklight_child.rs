// Harklight subprocess ownership. The lifetime lock is also inherited by the
// CLI, so a wrapper failure cannot be mistaken for that CLI having exited.
use std::fs::OpenOptions;
use std::io::{BufRead, Write};
use std::os::fd::AsRawFd;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const UNVERIFIED_EXIT: i32 = 125;
// Another child still holds the lifetime lock.
const LOCK_HELD_EXIT: i32 = 75;
// Enough for a child that was just told to stop to be reaped.
const LOCK_GRACE: Duration = Duration::from_secs(2);

pub fn run(args: &[String]) -> Result<i32, String> {
    if args.len() < 3 || args[0] != "--lock" {
        return Err("expected --lock <path> --wait | -- <executable> <args...>".into());
    }
    let path = std::path::Path::new(&args[1]);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .map_err(|e| e.to_string())?;
    if args[2] == "--wait" && args.len() == 3 {
        lock_exclusive(lock.as_raw_fd())?;
        return Ok(0);
    }
    let admit_before_start = args[2] == "--admit-before-start";
    let separator = if admit_before_start { 3 } else { 2 };
    if args.get(separator).map(String::as_str) != Some("--") || args.len() <= separator + 1 {
        return Err("expected command after --".into());
    }

    let stopped = Arc::new(AtomicBool::new(false));
    let child_pid = Arc::new(Mutex::new(None::<u32>));
    let requested_stop = Arc::new(AtomicBool::new(false));
    let input_stopped = stopped.clone();
    let input_pid = child_pid.clone();
    let input_stop = requested_stop.clone();
    let (release, released) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let stdin = std::io::stdin();
        let mut input = stdin.lock();
        let mut line = String::new();
        let continuing = input.read_line(&mut line).is_ok() && line == "continue\n";
        let _ = release.send(continuing);
        line.clear();
        let stop = continuing && input.read_line(&mut line).is_ok() && line == "stop\n";
        input_stopped.store(true, Ordering::SeqCst);
        if let Some(pid) = *input_pid.lock().unwrap() {
            let killed = unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) } == 0;
            input_stop.store(stop && killed, Ordering::SeqCst);
        }
    });

    // Do not wait for a child that outlived its own wrapper: the caller is
    // blocked meanwhile, and would leave this wrapper waiting when it gives up.
    if !lock_within_grace(lock.as_raw_fd(), &stopped)? {
        return Ok(if stopped.load(Ordering::SeqCst) {
            0
        } else {
            LOCK_HELD_EXIT
        });
    }
    // A wrapper that was still waiting for the lock when its port closed
    // must never launch later, after a restart barrier has passed.
    let mut input = libc::pollfd {
        fd: 0,
        events: libc::POLLHUP,
        revents: 0,
    };
    unsafe {
        libc::poll(&mut input, 1, 0);
    }
    if stopped.load(Ordering::SeqCst) || input.revents & libc::POLLHUP != 0 {
        return Ok(0);
    }

    // The caller registers the port after the lock is acquired. The Agent
    // must not run until that caller accepts responsibility for the child.
    if admit_before_start {
        announce(b"TIGHTBEAM_CHILD_LOCKED\n").map_err(|error| error.to_string())?;
        if !released.recv().unwrap_or(false) || stopped.load(Ordering::SeqCst) {
            return Ok(0);
        }
    }

    let fd = lock.as_raw_fd();
    let mut command = Command::new(&args[separator + 1]);
    command
        .args(&args[separator + 2..])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    unsafe {
        command.pre_exec(move || {
            if libc::fcntl(fd, libc::F_SETFD, 0) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn().map_err(|e| e.to_string())?;
    *child_pid.lock().unwrap() = Some(child.id());
    if stopped.load(Ordering::SeqCst) {
        let _ = child.kill();
    }
    let ready = announce(b"TIGHTBEAM_CHILD_READY\n");
    if ready.is_err() || (!admit_before_start && !released.recv().unwrap_or(false)) {
        let _ = child.kill();
    }
    let mut errors = child.stderr.take().unwrap();
    let copy_errors = std::thread::spawn(move || {
        let mut target = std::io::stderr();
        std::io::copy(&mut errors, &mut target)?;
        target.flush()
    });
    let mut output = child.stdout.take().unwrap();
    let copy = std::thread::spawn(move || {
        let mut target = std::io::stdout();
        std::io::copy(&mut output, &mut target)?;
        target.flush()
    });
    let Ok(status) = child.wait() else {
        eprintln!("child exit could not be verified");
        return Ok(UNVERIFIED_EXIT);
    };
    *child_pid.lock().unwrap() = None;
    let output = copy.join();
    let errors = copy_errors.join();
    if !matches!(output, Ok(Ok(()))) || !matches!(errors, Ok(Ok(()))) {
        eprintln!("child output forwarding could not be verified");
        return Ok(UNVERIFIED_EXIT);
    }
    // A successful explicit stop includes the reaped child and both drained
    // streams. Keep a natural exit status even when a stop raced that exit.
    drop(lock);
    if status.signal() == Some(libc::SIGKILL) && requested_stop.load(Ordering::SeqCst) {
        Ok(0)
    } else {
        Ok(status.code().unwrap_or(1))
    }
}

fn announce(line: &[u8]) -> std::io::Result<()> {
    let mut output = std::io::stdout().lock();
    output.write_all(line)?;
    output.flush()
}

fn lock_within_grace(fd: i32, stopped: &AtomicBool) -> Result<bool, String> {
    let started = Instant::now();
    loop {
        if unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) } == 0 {
            return Ok(true);
        }
        let error = std::io::Error::last_os_error();
        match error.kind() {
            std::io::ErrorKind::Interrupted => continue,
            std::io::ErrorKind::WouldBlock => {}
            _ => return Err(error.to_string()),
        }
        if stopped.load(Ordering::SeqCst) || started.elapsed() >= LOCK_GRACE {
            return Ok(false);
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn lock_exclusive(fd: i32) -> Result<(), String> {
    loop {
        if unsafe { libc::flock(fd, libc::LOCK_EX) } == 0 {
            return Ok(());
        }
        let error = std::io::Error::last_os_error();
        if error.kind() != std::io::ErrorKind::Interrupted {
            return Err(error.to_string());
        }
    }
}
