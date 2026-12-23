//! `tightbeam sandbox-exec '<spec>' -- <command> [args...]`
//!
//! The gateway puts this in front of the harness binary for a session whose
//! archetype declares `[sandbox]` (`lib/tightbeam/sandbox.ex`, `docs/SANDBOX.md`).
//! It runs on the harness's host as the harness's user: it checks that the host
//! can enforce a sandbox, resolves the spec's paths, writes the sandbox-runtime
//! settings and starts the command inside. Anything missing is a refusal; the
//! command never runs without its sandbox.
//!
//! What differs between operating systems is in `linux.rs` and `macos.rs`.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

mod inside;
mod paths;
pub mod proxy;
mod sign_in;

#[cfg(target_os = "linux")]
#[path = "linux.rs"]
mod host;
#[cfg(target_os = "macos")]
#[path = "macos.rs"]
mod host;

const USAGE: &str = "usage: tightbeam sandbox-exec <spec> -- <command> [args...]";
const SPEC_VERSION: u64 = 1;
/// Where the runtime lets every sandbox write (`getDefaultWritePaths`).
const RUNTIME_TEMP: [&str; 2] = ["/tmp/claude", "/private/tmp/claude"];
/// The oldest Node release the pinned sandbox-runtime supports.
const MINIMUM_NODE: (u64, u64) = (22, 12);

type Environment = BTreeMap<OsString, OsString>;

/// Set for everything in an archetype sandbox. sandbox-runtime has a variable of
/// its own, but sets it for everyone who uses it.
const MARKER: &str = "TIGHTBEAM_SANDBOX";

struct Spec(Value);

impl Spec {
    fn parse(encoded: &str) -> Result<Self, String> {
        let value: Value = serde_json::from_str(encoded)
            .map_err(|error| format!("the launch spec is not valid JSON: {error}"))?;
        if value["version"] != json!(SPEC_VERSION) {
            return Err(
                "the launch spec is from another Tightbeam version; update the CLI on this host"
                    .into(),
            );
        }
        Ok(Self(value))
    }

    fn path(&self, key: &str) -> Result<PathBuf, String> {
        self.0[key]
            .as_str()
            .map(PathBuf::from)
            .ok_or_else(|| format!("the launch spec has no {key}"))
    }

    fn list(&self, pointer: &str) -> Result<Vec<String>, String> {
        self.0
            .pointer(pointer)
            .and_then(Value::as_array)
            .and_then(|entries| {
                entries
                    .iter()
                    .map(|entry| entry.as_str().map(str::to_owned))
                    .collect()
            })
            .ok_or_else(|| format!("the launch spec has no {pointer}"))
    }
}

pub fn run(args: &[String]) -> Result<i32, String> {
    let result = match args.first() {
        Some(flag) if flag == inside::FLAG => inside::run(&args[1..]),
        _ => launch(args),
    };
    result.map_err(|error| format!("sandbox refused: {error}"))
}

fn launch(args: &[String]) -> Result<i32, String> {
    let [encoded, separator, command @ ..] = args else {
        return Err(USAGE.into());
    };
    if separator != "--" || command.is_empty() {
        return Err(USAGE.into());
    }

    let spec = Spec::parse(encoded)?;
    let mut environment = allowed_environment(&spec.list("/env")?);
    let search = environment.get(&OsString::from("PATH")).cloned();
    let host = host::check(search.as_deref())?;
    let runtime = spec.path("runtime")?;
    fs::metadata(&runtime).map_err(|error| {
        format!(
            "the sandbox runtime is not readable at {}: {error}",
            runtime.display()
        )
    })?;
    let node = Node::find(search.as_deref())?;
    node.lead_path(&mut environment);

    let workdir = spec.path("workdir")?;
    let temp = spec.path("temp")?;
    let private_home = spec.path("home")?;
    let sign_in = sign_in_pairs(&spec)?;
    for directory in [&workdir, &temp] {
        create_directory(directory)?;
    }

    let this =
        std::env::current_exe().map_err(|error| format!("could not find this program: {error}"))?;
    let home = user_home()?;
    let mut files = files(&spec, &host, &node, &environment, &workdir, &home)?;
    let real_workdir = fs::canonicalize(&workdir)
        .map_err(|error| format!("could not find {}: {error}", workdir.display()))?;
    // The runtime shows such a link read-only, or not at all where it leads out of
    // its top folder, so `inside` makes it.
    if host::OWN_FILES && real_workdir != workdir {
        files.write.retain(|path| *path != workdir);
    }
    let state = State::create(&workdir)?;
    exclude_from_git(&state, &mut environment)?;
    let switches = spec.list("/switches")?;
    let declared: Vec<PathBuf> = spec.list("/read")?.into_iter().map(PathBuf::from).collect();
    let mut settings = settings(&spec, &files, &state)?;
    host.configure(
        &mut settings,
        &mut environment,
        &Launch {
            temp: &temp,
            state: &state.root,
            home: &home,
            write: &files.write,
            granted: &files.granted,
            declared: &declared,
            switches: &switches,
        },
    )?;
    let settings = Value::Object(settings);
    let settings_path = state.root.join("settings.json");
    fs::write(&settings_path, settings.to_string())
        .map_err(|error| format!("could not write {}: {error}", settings_path.display()))?;

    sign_in::keep(&private_home, sign_in)?;

    // sandbox-runtime protects the project files of the directory it starts in,
    // such as .git/config and .mcp.json. A session owns its workdir, so start it
    // in an empty directory and enter the workdir inside the sandbox.
    let loopback = if host::OWN_LOOPBACK {
        inside::loopback_ports(&spec.list("/domains")?)
    } else {
        String::new()
    };
    let error = Command::new(&node.executable)
        .arg(&runtime)
        .arg("--settings")
        .arg(&settings_path)
        .arg("--")
        .arg(&this)
        .args(["sandbox-exec", inside::FLAG])
        .args([&workdir, &real_workdir])
        .args([loopback.as_str(), "--"])
        .args(command)
        .current_dir(state.root.join("cwd"))
        .env_clear()
        .envs(&environment)
        // The runtime's own sockets, and the TMPDIR it gives the command.
        .env("TMPDIR", state.root.join("run"))
        .env("CLAUDE_CODE_TMPDIR", &temp)
        .env(MARKER, "1")
        .exec();

    Err(format!("the sandbox runtime could not start: {error}"))
}

/// The inherited variables the spec names. `PREFIX_*` allows a prefix.
fn allowed_environment(names: &[String]) -> Environment {
    std::env::vars_os()
        .filter(|(name, _)| {
            names.iter().any(|allowed| match allowed.strip_suffix('*') {
                Some(prefix) => name.as_bytes().starts_with(prefix.as_bytes()),
                None => name == allowed.as_str(),
            })
        })
        .collect()
}

/// Keep Tightbeam's files in a workdir out of a checkout's changes. Outside a
/// sandbox the gateway adds them to the checkout's own exclude file, but it must
/// not write where an agent decides what a name leads to.
fn exclude_from_git(state: &State, environment: &mut Environment) -> Result<(), String> {
    let path = state.root.join("run/git-exclude");
    let names = ".tightbeam-session\n.tightbeam-rail-scope.json\ntightbeam__*\n";
    fs::write(&path, names)
        .map_err(|error| format!("could not write {}: {error}", path.display()))?;
    // After any settings the archetype grants the same way.
    let count = OsString::from("GIT_CONFIG_COUNT");
    let granted = environment.get(&count).and_then(|value| value.to_str());
    let next: usize = granted.and_then(|value| value.parse().ok()).unwrap_or(0);
    environment.insert(count, (next + 1).to_string().into());
    environment.insert(
        format!("GIT_CONFIG_KEY_{next}").into(),
        "core.excludesFile".into(),
    );
    environment.insert(format!("GIT_CONFIG_VALUE_{next}").into(), path.into());
    Ok(())
}

fn create_directory(path: &Path) -> Result<(), String> {
    fs::create_dir_all(path)
        .map_err(|error| format!("could not create {}: {error}", path.display()))
}

/// What the per-OS settings are made from.
#[cfg_attr(target_os = "linux", allow(dead_code))]
pub struct Launch<'a> {
    /// The session's private temporary folder.
    pub temp: &'a Path,
    /// This launch's own files, which the agent cannot write.
    pub state: &'a Path,
    /// The home of the user the harness runs as.
    pub home: &'a Path,
    pub write: &'a [PathBuf],
    /// The archetype's grants as it names them, without those skipped.
    pub granted: &'a [PathBuf],
    /// What the harness declares it reads.
    pub declared: &'a [PathBuf],
    /// What the harness cannot run without (`sandbox_needs/3`).
    pub switches: &'a [String],
}

/// The account's sign-in files, and where the private home has them.
fn sign_in_pairs(spec: &Spec) -> Result<Vec<sign_in::Pair>, String> {
    let entries = spec.0["sign_in"].as_array();
    let pairs = entries.and_then(|entries| {
        entries
            .iter()
            .map(|entry| {
                Some(sign_in::Pair {
                    inside: entry["inside"].as_str()?.into(),
                    outside: entry["outside"].as_str()?.into(),
                    renews: serde_json::from_value(entry["renews"].clone()).ok()?,
                })
            })
            .collect()
    });
    pairs.ok_or_else(|| "the launch spec has no sign_in".into())
}

struct Files {
    read: Vec<PathBuf>,
    write: Vec<PathBuf>,
    deny: Vec<PathBuf>,
    protect: Vec<PathBuf>,
    granted: Vec<PathBuf>,
}

fn files(
    spec: &Spec,
    host: &host::Host,
    node: &Node,
    environment: &Environment,
    workdir: &Path,
    home: &Path,
) -> Result<Files, String> {
    let mut own = vec![workdir.to_owned(), spec.path("temp")?];
    for path in spec.list("/write")? {
        let path = PathBuf::from(path);
        create_directory(&path)?;
        own.push(path);
    }
    let mut granted_paths = granted(spec, "/grants/write", workdir, home)?;
    let (writable, planted) = paths::Writable::settle(own, granted_paths.clone())?;
    for path in &planted {
        skipped_link("write", path);
    }
    granted_paths.retain(|path| !planted.contains(path));

    let mut needed: Vec<PathBuf> = host::SYSTEM_READ_PATHS.iter().map(PathBuf::from).collect();
    needed.extend(host.read_paths());
    needed.extend(node.read_paths());
    needed.extend(std::env::current_exe());
    needed.extend(spec.list("/read")?.into_iter().map(PathBuf::from));
    for name in spec.list("/executables")? {
        needed.extend(executable_paths(&name, environment));
    }
    let mut read: Vec<PathBuf> = needed
        .iter()
        .filter_map(|path| writable.readable(path).ok())
        .flatten()
        .collect();
    for grant in ["read", "credentials"] {
        for path in granted(spec, &format!("/grants/{grant}"), workdir, home)? {
            match writable.readable(&path) {
                Ok(entries) => {
                    read.extend(entries);
                    granted_paths.push(path);
                }
                Err(()) => skipped_link(grant, &path),
            }
        }
    }

    Ok(Files {
        read,
        write: writable.entries(),
        // Following a link here only hides more.
        deny: existing(granted(spec, "/grants/deny", workdir, home)?),
        protect: spec
            .list("/protect")?
            .into_iter()
            .map(PathBuf::from)
            .collect(),
        granted: granted_paths,
    })
}

fn skipped_link(grant: &str, path: &Path) {
    eprintln!(
        "sandbox: skipped {grant} {}: it leads through a link in a folder the agent can write",
        path.display()
    );
}

/// The archetype's own paths for one grant, without those missing on this host.
fn granted(
    spec: &Spec,
    pointer: &str,
    workdir: &Path,
    home: &Path,
) -> Result<Vec<PathBuf>, String> {
    let paths = spec.list(pointer)?.into_iter().filter_map(|entry| {
        let path = resolve(&entry, workdir, home);
        if path.exists() {
            Some(path)
        } else {
            eprintln!(
                "sandbox: skipped {} {entry}: {} does not exist",
                pointer.trim_start_matches("/grants/"),
                path.display()
            );
            None
        }
    });
    Ok(paths.collect())
}

/// `~/...` is the home of the user the harness runs as; other relative paths
/// start at the workdir.
fn resolve(entry: &str, workdir: &Path, home: &Path) -> PathBuf {
    let joined = match entry.strip_prefix('~') {
        Some(rest) => home.join(rest.trim_start_matches('/')),
        None => workdir.join(entry),
    };
    let mut path = PathBuf::new();
    for component in joined.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                path.pop();
            }
            other => path.push(other),
        }
    }
    path
}

/// Each existing path under the name given and, when a link leads elsewhere,
/// where it really is: the sandbox has to show both.
fn existing(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut kept = Vec::new();
    for path in paths {
        let Ok(real) = fs::canonicalize(&path) else {
            continue;
        };
        for candidate in [path, real] {
            if !kept.contains(&candidate) {
                kept.push(candidate);
            }
        }
    }
    kept
}

/// The user's home from the account database: a harness may set its own `HOME`.
fn user_home() -> Result<PathBuf, String> {
    let mut entry = unsafe { std::mem::zeroed::<libc::passwd>() };
    let mut result = std::ptr::null_mut();
    let mut buffer = vec![0_u8; 16_384];
    let status = unsafe {
        libc::getpwuid_r(
            libc::getuid(),
            &mut entry,
            buffer.as_mut_ptr().cast(),
            buffer.len(),
            &mut result,
        )
    };
    if status != 0 || result.is_null() {
        return Err("this user has no home directory in the account database".into());
    }
    let home = unsafe { std::ffi::CStr::from_ptr(entry.pw_dir) };
    Ok(PathBuf::from(std::ffi::OsStr::from_bytes(home.to_bytes())))
}

/// Find a program on a search path.
fn find_program(name: &str, search: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    std::env::split_paths(search?)
        .filter(|directory| directory.is_absolute())
        .map(|directory| directory.join(name))
        .find(|path| {
            fs::metadata(path)
                .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        })
}

/// What a harness-named program needs visible: itself, and the npm packages it
/// is installed among when it is a script of one.
fn executable_paths(name: &str, environment: &Environment) -> Vec<PathBuf> {
    let found = if let Some(variable) = name.strip_prefix('$') {
        environment
            .get(&OsString::from(variable))
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
    } else if name.starts_with('/') {
        Some(PathBuf::from(name))
    } else {
        find_program(
            name,
            environment
                .get(&OsString::from("PATH"))
                .map(OsString::as_os_str),
        )
    };
    let Some(found) = found else {
        return Vec::new();
    };
    let packages = fs::canonicalize(&found).ok().and_then(|real| {
        real.ancestors()
            .filter(|path| path.ends_with("node_modules"))
            .last()
            .map(Path::to_owned)
    });
    [Some(found), packages].into_iter().flatten().collect()
}

struct Node {
    executable: PathBuf,
}

impl Node {
    /// The Node a version manager's shim or link finally runs.
    fn find(search: Option<&std::ffi::OsStr>) -> Result<Self, String> {
        let wanted = format!("Node.js {}.{} or newer", MINIMUM_NODE.0, MINIMUM_NODE.1);
        let found = find_program("node", search)
            .ok_or_else(|| format!("{wanted} is not on the harness PATH"))?;
        let output = Command::new(&found)
            .args(["-p", "process.execPath + '\\n' + process.versions.node"])
            .output()
            .map_err(|error| format!("{} could not run: {error}", found.display()))?;
        let text = String::from_utf8_lossy(&output.stdout);
        let mut lines = text.lines();
        let (Some(executable), Some(version)) = (lines.next(), lines.next()) else {
            return Err(format!(
                "{} did not report its version: {}",
                found.display(),
                String::from_utf8_lossy(&output.stderr).trim()
            ));
        };
        let mut parts = version.split('.').map(|part| part.parse().unwrap_or(0));
        if (parts.next().unwrap_or(0), parts.next().unwrap_or(0)) < MINIMUM_NODE {
            return Err(format!("{wanted} is required; this host runs {version}"));
        }
        Ok(Self {
            executable: PathBuf::from(executable),
        })
    }

    /// Its own directory first on `PATH`, so a shim outside the sandbox is not
    /// what `node` finds.
    fn lead_path(&self, environment: &mut Environment) {
        let Some(directory) = self.executable.parent() else {
            return;
        };
        let current = environment
            .get(&OsString::from("PATH"))
            .cloned()
            .unwrap_or_default();
        // The CLI's directory stays ahead: Tightbeam's own programs win.
        let mut entries: Vec<PathBuf> = std::env::split_paths(&current).collect();
        if entries.iter().any(|entry| entry == directory) {
            return;
        }
        entries.insert(entries.len().min(1), directory.to_owned());
        if let Ok(joined) = std::env::join_paths(entries) {
            environment.insert("PATH".into(), joined);
        }
    }

    fn read_paths(&self) -> Vec<PathBuf> {
        let Some(directory) = self.executable.parent() else {
            return Vec::new();
        };
        let mut paths: Vec<PathBuf> = ["node", "npm", "npx", "corepack"]
            .iter()
            .map(|name| directory.join(name))
            .collect();
        paths.push(self.executable.clone());
        if let Some(prefix) = directory.parent() {
            paths.push(prefix.join("lib/node_modules"));
        }
        paths
    }
}

/// Remove a folder, if it is there, that an agent may have closed parts of: Go's
/// module cache, for one, is read-only, and macOS lets it mark files unchangeable.
/// No step follows links.
fn remove(root: &Path) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    const CHANGEABLE: &[&str] = &[
        "(",
        "-flags",
        "+uchg,uappnd",
        "-exec",
        "chflags",
        "-h",
        "nouchg,nouappnd",
        "{}",
        ";",
        "-o",
        "-true",
        ")",
    ];
    #[cfg(not(target_os = "macos"))]
    const CHANGEABLE: &[&str] = &[];

    match fs::remove_dir_all(root) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {
            Command::new("find")
                .arg(root)
                .args(CHANGEABLE)
                .args(["-type", "d", "!", "-perm", "-700"])
                .args(["-exec", "chmod", "u+rwx", "{}", ";"])
                .output()?;
            fs::remove_dir_all(root)
        }
        result => result,
    }
}

/// Files for one launch, outside every path the agent can reach: the settings,
/// the runtime's sockets and the empty directory it starts in. The name is short
/// because a unix socket path is limited to about 100 bytes, and fixed for one
/// session and user so that the next launch replaces it.
struct State {
    root: PathBuf,
}

impl State {
    fn create(workdir: &Path) -> Result<Self, String> {
        // Cursor runs as a user of its own, who could not replace the folder an
        // agent left when it ran another harness.
        let mut owned = workdir.as_os_str().as_bytes().to_vec();
        owned.extend(unsafe { libc::getuid() }.to_le_bytes());
        let name: String = Sha256::digest(&owned)
            .iter()
            .take(8)
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let root = PathBuf::from("/tmp").join(format!("tightbeam-sandbox-{name}"));

        remove(&root).map_err(|error| format!("could not replace {}: {error}", root.display()))?;
        for directory in [root.clone(), root.join("run"), root.join("cwd")] {
            fs::DirBuilder::new()
                .mode(0o700)
                .create(&directory)
                .map_err(|error| format!("could not create {}: {error}", directory.display()))?;
        }
        Ok(Self { root })
    }
}

fn settings(spec: &Spec, files: &Files, state: &State) -> Result<Map<String, Value>, String> {
    let mut read = files.read.clone();
    read.extend(existing(vec![state.root.join("run")]));
    // The runtime shows a writable path inside a hidden one only if it is
    // readable too.
    read.extend(files.write.iter().cloned());

    let mut deny = vec![PathBuf::from("/")];
    deny.extend(files.deny.iter().cloned());
    // The runtime lets every sandbox write its default temporary folder, which
    // the host's other sandboxes share. Ours have one of their own.
    // Reading it cannot be denied: the runtime puts it back over that.
    let mut deny_write = files.protect.clone();
    deny_write.extend(RUNTIME_TEMP.iter().map(PathBuf::from));

    let mut settings = Map::new();
    settings.insert(
        "network".into(),
        json!({ "allowedDomains": spec.list("/domains")?, "deniedDomains": [] }),
    );
    settings.insert(
        "filesystem".into(),
        json!({
            "denyRead": strings(&deny)?,
            "allowRead": strings(&read)?,
            "allowWrite": strings(&files.write)?,
            "denyWrite": strings(&deny_write)?,
        }),
    );
    Ok(settings)
}

fn strings(paths: &[PathBuf]) -> Result<Vec<&str>, String> {
    paths
        .iter()
        .map(|path| {
            path.to_str()
                .ok_or_else(|| format!("{} is not valid UTF-8", path.display()))
        })
        .collect()
}
