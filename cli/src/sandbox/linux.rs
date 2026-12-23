//! Archetype sandboxes on Linux: bubblewrap namespaces, with network traffic
//! relayed to the allowlist proxy by socat.

use std::ffi::OsStr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use super::{Environment, Launch};
use serde_json::{Map, Value, json};

/// Operating system and toolchain files. Everything else at the root is hidden,
/// including `/run`, `/tmp` and `/var`, where host sockets are.
pub const SYSTEM_READ_PATHS: &[&str] = &[
    "/usr",
    "/bin",
    "/sbin",
    "/lib",
    "/lib32",
    "/lib64",
    "/etc",
    "/nix/store",
];

/// Whether the sandbox has a loopback apart from the host's, so that a granted
/// loopback port has to be brought inside.
pub const OWN_LOOPBACK: bool = true;

/// Whether the sandbox shows files of its own, so that a workdir that is a link
/// has to be made a link inside.
pub const OWN_FILES: bool = true;

pub struct Host {
    bwrap: PathBuf,
    socat: PathBuf,
}

/// Find what enforcement needs, then prove this user may build a sandbox: some
/// distributions restrict user namespaces, and only trying one tells.
pub fn check(search: Option<&OsStr>) -> Result<Host, String> {
    let bwrap = super::find_program("bwrap", search);
    let socat = super::find_program("socat", search);
    let bash = super::find_program("bash", search);
    let (Some(bwrap), Some(socat), Some(_)) = (&bwrap, &socat, &bash) else {
        let missing: Vec<&str> = [
            ("bubblewrap (bwrap)", bwrap.is_none()),
            ("socat", socat.is_none()),
            ("bash", bash.is_none()),
        ]
        .into_iter()
        .filter_map(|(name, missing)| missing.then_some(name))
        .collect();
        return Err(format!(
            "this host is missing {}; install it with the system package manager",
            missing.join(" and ")
        ));
    };

    // An agent that can make namespaces of its own can take a denied or read-only
    // path's mount away. The runtime has bwrap forbid that where it can, and
    // starts the sandbox without a word where it cannot.
    let setuid = bwrap
        .metadata()
        .is_ok_and(|meta| meta.permissions().mode() & 0o4000 != 0);
    if setuid || !output(bwrap, &["--help"])?.contains("--disable-userns") {
        return Err(format!(
            "this host needs bubblewrap 0.8 or newer, not setuid; {} is {}{}",
            bwrap.display(),
            output(bwrap, &["--version"])?.trim(),
            if setuid { ", setuid" } else { "" }
        ));
    }

    let output = Command::new(bwrap)
        .args(["--unshare-user", "--unshare-pid", "--unshare-net"])
        .arg("--disable-userns")
        .args([
            "--ro-bind",
            "/",
            "/",
            "--proc",
            "/proc",
            "--",
            "/bin/sh",
            "-c",
            ":",
        ])
        .output()
        .map_err(|error| format!("{} could not run: {error}", bwrap.display()))?;
    if !output.status.success() {
        return Err(format!(
            "bubblewrap cannot create a sandbox on this host, which usually means it restricts \
             unprivileged user namespaces: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }

    Ok(Host {
        bwrap: bwrap.clone(),
        socat: socat.clone(),
    })
}

fn output(program: &Path, args: &[&str]) -> Result<String, String> {
    let output = Command::new(program)
        .args(args)
        .output()
        .map_err(|error| format!("{} could not run: {error}", program.display()))?;
    Ok(format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    ))
}

impl Host {
    /// socat also runs inside the sandbox, wherever this host keeps it.
    pub fn read_paths(&self) -> Vec<PathBuf> {
        vec![self.socat.clone()]
    }

    pub fn configure(
        &self,
        settings: &mut Map<String, Value>,
        _environment: &mut Environment,
        _launch: &Launch,
    ) -> Result<(), String> {
        // The runtime's own unix socket filter does not start under Ubuntu's
        // AppArmor profile for bwrap, and harness tools use sockets between
        // their own processes. A host socket is out of reach only where its
        // directory is hidden: granting a directory grants the sockets in it.
        settings["network"]["allowAllUnixSockets"] = json!(true);
        settings.insert("bwrapPath".into(), json!(self.bwrap));
        settings.insert("socatPath".into(), json!(self.socat));
        // Only used to look for project files under the empty start directory.
        settings.insert("ripgrep".into(), json!({ "command": "/bin/true" }));
        Ok(())
    }
}
