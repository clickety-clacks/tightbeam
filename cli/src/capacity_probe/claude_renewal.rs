use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::child_process::{RunError, supervise};

pub(super) fn run(home: &Path, binary: &Path) -> Result<i32, String> {
    let writer_fd = std::env::var("TIGHTBEAM_ACCOUNT_WRITER_FD")
        .ok()
        .and_then(|value| value.parse::<i32>().ok());

    // The launcher supplies this descriptor only to receipt-managed writers.
    if !writer_fd.is_some_and(|fd| fd > 2 && unsafe { libc::fcntl(fd, libc::F_GETFD) } >= 0) {
        return Err("Claude renewal requires an account writer lease".into());
    }

    renew(home, binary).map_err(|_| "Claude credential renewal did not complete".into())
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

    Ok(status.code().unwrap_or(1))
}
