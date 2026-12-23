//! Archetype sandboxes on macOS.
//!
//! sandbox-runtime turns its settings into a Seatbelt profile and starts the
//! command under `/usr/bin/sandbox-exec`. Seatbelt has no mounts: a hidden path
//! is still named, and opening it fails with "Operation not permitted".

use std::collections::BTreeSet;
use std::ffi::{CStr, OsStr, OsString};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::{Map, Value, json};

use super::{Environment, Launch};

const SANDBOX_EXEC: &str = "/usr/bin/sandbox-exec";

pub const SYSTEM_READ_PATHS: &[&str] = &[
    "/usr",
    "/bin",
    "/sbin",
    "/System",
    // Not all of `/dev`: the user's other terminals are there, and a program that
    // can open one reads what is typed in it.
    "/dev/dtracehelper",
    "/dev/fd",
    "/dev/null",
    "/dev/random",
    "/dev/stderr",
    "/dev/stdin",
    "/dev/stdout",
    "/dev/urandom",
    "/dev/zero",
    "/private/etc",
    "/private/var/select",
    "/private/var/db/timezone",
    "/Library/Apple",
    "/Library/Developer",
    "/Library/Perl",
    "/Library/Ruby",
    "/Library/Preferences/.GlobalPreferences.plist",
    // Whether the Xcode licence is accepted: Apple's git and clang ask.
    "/Library/Preferences/com.apple.dt.Xcode.plist",
    // Homebrew's programs, without the data its services keep in `var`.
    "/opt/homebrew/Caskroom",
    "/opt/homebrew/Cellar",
    "/opt/homebrew/Frameworks",
    "/opt/homebrew/bin",
    "/opt/homebrew/etc",
    "/opt/homebrew/include",
    "/opt/homebrew/lib",
    "/opt/homebrew/opt",
    "/opt/homebrew/sbin",
    "/opt/homebrew/share",
];

/// Links that programs read as links, as patterns: the runtime grants what a plain
/// path leads to instead, and `/var` would open everything under `/private/var`.
/// Apple's git, clang and python3 find the selected Xcode by the last one.
const LINKS: [&str; 4] = [
    "/va[r]",
    "/tm[p]",
    "/et[c]",
    "/private/var/db/xcode_select_lin[k]",
];

/// A name the agent cannot use in the folders it may write.
const PIN: &str = ".tightbeam-sandbox";

/// Whether the sandbox has a loopback apart from the host's, so that a granted
/// loopback port has to be brought inside.
pub const OWN_LOOPBACK: bool = false;

/// Whether the sandbox shows files of its own, so that a workdir that is a link
/// has to be made a link inside.
pub const OWN_FILES: bool = false;

pub struct Host;

pub fn check(_search: Option<&OsStr>) -> Result<Host, String> {
    // A process that is already in a sandbox cannot start another one.
    let output = Command::new(SANDBOX_EXEC)
        .args(["-p", "(version 1)(allow default)", "/usr/bin/true"])
        .output()
        .map_err(|error| format!("{SANDBOX_EXEC} could not run: {error}"))?;
    if output.status.success() {
        Ok(Host)
    } else {
        Err(format!(
            "macOS did not start a sandbox here: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ))
    }
}

impl Host {
    pub fn read_paths(&self) -> Vec<PathBuf> {
        // Where Apple's git, clang and python3 remember the real tools' paths.
        // Each run is slow and prints errors without it.
        let cache = user_temp_directory().map(|directory| directory.join("xcrun_db"));
        [cache, xcode()].into_iter().flatten().collect()
    }

    /// Finish the settings, and change the environment, for this system.
    pub fn configure(
        &self,
        settings: &mut Map<String, Value>,
        environment: &mut Environment,
        launch: &Launch,
    ) -> Result<(), String> {
        // No socket works by default, not even one the agent makes itself.
        settings["network"]["allowUnixSockets"] = json!([launch.temp]);
        let mut also_read = LINKS.map(String::from).to_vec();
        for switch in launch.switches {
            match switch.as_str() {
                "allowPty" => {
                    settings.insert(switch.clone(), true.into());
                    also_read.push("/dev".into());
                }
                "enableWeakerNetworkIsolation" => {
                    settings.insert(switch.clone(), true.into());
                }
                _ => settings["network"][switch.as_str()] = true.into(),
            }
        }

        let filesystem = &mut settings["filesystem"];
        if let Some(home) = PrivateHome::create(environment, launch)? {
            also_read.push(home.path.clone());
            extend(&mut filesystem["allowWrite"], vec![home.path]);
            extend(&mut filesystem["denyWrite"], home.protect);
        }
        extend(&mut filesystem["allowRead"], also_read);
        // An agent could put a link in place of a folder it may write, and its
        // next launch would grant what the link names. The runtime keeps every
        // folder above a protected path in place, whether or not that exists.
        let writable = filesystem["allowWrite"].as_array().into_iter().flatten();
        let pins = writable
            .filter_map(|path| Some(format!("{}/{PIN}", path.as_str()?)))
            .collect();
        extend(&mut filesystem["denyWrite"], pins);
        // The runtime applies a plain path hidden inside a readable one last, so
        // it also hides what is granted beneath it. A pattern leaves that out.
        if let Some(hidden) = filesystem["denyRead"].as_array_mut() {
            for path in hidden {
                if let Some(pattern) = path.as_str().and_then(as_pattern) {
                    *path = pattern.into();
                }
            }
        }

        // Programs connect to a loopback address directly whatever proxy is set.
        let network = &mut settings["network"];
        let ports = granted_loopback_ports(&network["allowedDomains"]);
        network["allowLocalPorts"] = ports.into();
        Ok(())
    }
}

fn granted_loopback_ports(domains: &Value) -> Vec<u16> {
    let entries = domains.as_array().into_iter().flatten();
    entries
        .filter_map(|entry| entry.as_str()?.rsplit_once(':'))
        .filter(|(host, _)| ["127.0.0.1", "localhost", "[::1]"].contains(host))
        .filter_map(|(_, port)| port.parse().ok())
        .collect()
}

fn extend(list: &mut Value, entries: Vec<String>) {
    if let Some(list) = list.as_array_mut() {
        list.extend(entries.into_iter().map(Value::from));
    }
}

/// A home of the agent's own, with links to what it may use in the user's.
/// Programs stop when a file in their home is hidden: opening one fails as
/// forbidden, not as missing, and git for one then refuses to run.
struct PrivateHome {
    path: String,
    /// Links the agent must not replace: they lead to what its harness obeys.
    protect: Vec<String>,
}

impl PrivateHome {
    /// None when the home it has is one it may use as it is.
    fn create(environment: &mut Environment, launch: &Launch) -> Result<Option<Self>, String> {
        let usable = |home: &OsString| {
            let mut granted = launch.write.iter().chain(launch.granted);
            granted.any(|path| Path::new(home).starts_with(path))
        };
        if environment.get(OsStr::new("HOME")).is_some_and(usable) {
            return Ok(None);
        }

        // Beside the session's temporary folder, where the agent cannot replace
        // it and retirement removes it. A harness that runs as another user cannot
        // make it there.
        let beside = launch.temp.with_file_name("user");
        let home = match super::remove(&beside).and_then(|()| fs::create_dir(&beside)) {
            Ok(()) => beside,
            Err(_) => {
                let home = launch.state.join("home");
                fs::create_dir(&home)
                    .map_err(|error| format!("could not create {}: {error}", home.display()))?;
                home
            }
        };

        // Sorted, so that a folder comes before what it holds.
        let paths: BTreeSet<_> = launch.declared.iter().chain(launch.granted).collect();
        let mut protect = Vec::new();
        for path in paths {
            let link = link_home(&home, path, launch.home)?;
            if launch.declared.contains(path) {
                protect.extend(link.as_deref().and_then(Path::to_str).and_then(as_pattern));
            }
        }

        let path = home.to_string_lossy().into_owned();
        environment.insert("HOME".into(), home.into());
        Ok(Some(Self { path, protect }))
    }
}

/// Link a path in the user's home at the same place in the agent's.
fn link_home(home: &Path, path: &Path, user_home: &Path) -> Result<Option<PathBuf>, String> {
    let Ok(relative) = path.strip_prefix(user_home) else {
        return Ok(None);
    };
    let link = home.join(relative);
    if relative.as_os_str().is_empty() || link.exists() || !path.exists() {
        return Ok(None);
    }
    let failed = |error| format!("could not link {}: {error}", link.display());
    if let Some(parent) = link.parent() {
        fs::create_dir_all(parent).map_err(failed)?;
    }
    symlink(path, &link).map_err(failed)?;
    Ok(Some(link))
}

/// A pattern that matches only this path: `/a/bc` as `/a/b[c]`. None where a
/// pattern could miss the path: the runtime reads these characters its own way,
/// and matches bytes. A plain path is safe, and only hides more.
fn as_pattern(path: &str) -> Option<String> {
    let last = path.chars().last().filter(char::is_ascii_alphanumeric)?;
    if path.contains(['[', ']', '*', '?']) {
        return None;
    }
    let rest = &path[..path.len() - last.len_utf8()];
    Some(format!("{rest}[{last}]"))
}

/// The user's own folder under `/var/folders`.
fn user_temp_directory() -> Option<PathBuf> {
    let mut buffer = [0_u8; libc::PATH_MAX as usize];
    let length = unsafe {
        libc::confstr(
            libc::_CS_DARWIN_USER_TEMP_DIR,
            buffer.as_mut_ptr().cast(),
            buffer.len(),
        )
    };
    let path = CStr::from_bytes_until_nul(&buffer).ok()?;
    (length > 0).then(|| PathBuf::from(OsStr::from_bytes(path.to_bytes())))
}

/// The Xcode whose tools `/usr/bin/git` and the others run, when it is not the
/// command line tools in `/Library/Developer`.
fn xcode() -> Option<PathBuf> {
    let output = Command::new("/usr/bin/xcode-select")
        .arg("-p")
        .output()
        .ok()?;
    let directory = PathBuf::from(String::from_utf8(output.stdout).ok()?.trim_end());
    directory
        .ancestors()
        .find(|path| path.extension() == Some(OsStr::new("app")))
        .map(Path::to_owned)
}
