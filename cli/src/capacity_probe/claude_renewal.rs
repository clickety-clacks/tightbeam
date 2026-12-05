use std::env::VarError;
use std::io::{self, Write};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::child_process::{RunError, supervise};

pub(super) fn run(home: &Path, binary: &Path) -> Result<i32, String> {
    let writer_fd = match std::env::var("TIGHTBEAM_ACCOUNT_WRITER_FD") {
        Ok(value) => match value.parse::<i32>() {
            Ok(fd) => Some(fd),
            Err(_) => {
                warn("invalid writer descriptor");
                None
            }
        },
        Err(VarError::NotPresent) => None,
        Err(VarError::NotUnicode(_)) => {
            warn("invalid writer descriptor encoding");
            None
        }
    };

    // The launcher supplies this descriptor only to receipt-managed writers.
    if !writer_fd.is_some_and(|fd| fd > 2 && unsafe { libc::fcntl(fd, libc::F_GETFD) } >= 0) {
        return Err("Claude renewal requires an account writer lease".into());
    }

    renew(home, binary).map_err(|cause| {
        let category = match cause {
            RunError::Interrupted { .. } => "interrupted",
            RunError::Spawn(error) => match error.kind() {
                io::ErrorKind::NotFound => "spawn executable missing",
                io::ErrorKind::PermissionDenied => "spawn permission denied",
                _ => "spawn failed",
            },
            RunError::Failed(message)
                if message.starts_with(
                    "Claude credential renewal did not finish before its onboarding lease expired",
                ) =>
            {
                "timed out"
            }
            RunError::Failed(_) => "supervision failed",
        };
        warn(category);
        "Claude credential renewal did not complete".into()
    })
}

fn warn(category: &str) {
    let _ = writeln!(io::stderr().lock(), "Claude renewal: {category}");
}

pub(super) fn renew(home: &Path, binary: &Path) -> Result<i32, RunError> {
    let mut command = Command::new(binary);
    command
        .args(["auth", "status"])
        .current_dir(home)
        .env("CLAUDE_CONFIG_DIR", home)
        .env("DISABLE_AUTOUPDATER", "1")
        .env("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1")
        .env_remove("CLAUDE_CODE_OAUTH_TOKEN")
        .env_remove("ANTHROPIC_API_KEY")
        .env_remove("ANTHROPIC_AUTH_TOKEN")
        .env_remove("TIGHTBEAM_ACCOUNT_WRITER_FD")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0);

    let (_, status) = supervise(
        command,
        "Claude credential renewal",
        Instant::now() + Duration::from_secs(15),
        |child| {
            while !child.exited()? {
                if let Some(error) = child.interrupted().or_else(|| child.expired()) {
                    return Err(error);
                }
                child.wait(None);
            }
            Ok(())
        },
    )?;

    if status.signal().is_some() {
        warn("child terminated by signal");
    }

    Ok(status.code().unwrap_or(1))
}
