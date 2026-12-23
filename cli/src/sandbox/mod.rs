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
pub mod proxy;

#[cfg(target_os = "linux")]
#[path = "linux.rs"]
mod host;
#[cfg(target_os = "macos")]
#[path = "macos.rs"]
mod host;

const USAGE: &str = "usage: tightbeam sandbox-exec <spec> -- <command> [args...]";
const SPEC_VERSION: u64 = 1;
/// The oldest Node release the pinned sandbox-runtime supports.
const MINIMUM_NODE: (u64, u64) = (22, 12);

type Environment = BTreeMap<OsString, OsString>;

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
    for directory in [&workdir, &temp] {
        create_directory(directory)?;
    }

    let this =
        std::env::current_exe().map_err(|error| format!("could not find this program: {error}"))?;
    let mut files = files(&spec, &host, &node, &environment, &workdir, &temp)?;
    files.read.extend(existing(vec![this.clone()]));
    let state = State::create(&workdir, &files.write)?;
    let settings = settings(&spec, &host, files, &state)?;
    let settings_path = state.root.join("settings.json");
    fs::write(&settings_path, settings.to_string())
        .map_err(|error| format!("could not write {}: {error}", settings_path.display()))?;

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
        .arg(&workdir)
        .args([loopback.as_str(), "--"])
        .args(command)
        .current_dir(state.root.join("cwd"))
        .env_clear()
        .envs(&environment)
        // The runtime's own sockets, and the TMPDIR it gives the command.
        .env("TMPDIR", state.root.join("run"))
        .env("CLAUDE_CODE_TMPDIR", &temp)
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

fn create_directory(path: &Path) -> Result<(), String> {
    fs::create_dir_all(path)
        .map_err(|error| format!("could not create {}: {error}", path.display()))
}

struct Files {
    read: Vec<PathBuf>,
    write: Vec<PathBuf>,
    deny: Vec<PathBuf>,
}

fn files(
    spec: &Spec,
    host: &host::Host,
    node: &Node,
    environment: &Environment,
    workdir: &Path,
    temp: &Path,
) -> Result<Files, String> {
    let mut read: Vec<PathBuf> = host::SYSTEM_READ_PATHS.iter().map(PathBuf::from).collect();
    read.extend(host.read_paths());
    read.extend(node.read_paths());
    read.extend(spec.list("/read")?.into_iter().map(PathBuf::from));
    for name in spec.list("/executables")? {
        read.extend(executable_paths(&name, environment));
    }

    let mut write = vec![workdir.to_owned(), temp.to_owned()];
    for path in spec.list("/write")? {
        let path = PathBuf::from(path);
        create_directory(&path)?;
        write.push(path);
    }

    let mut deny: Vec<PathBuf> = spec.list("/hide")?.into_iter().map(PathBuf::from).collect();

    let home = user_home()?;
    read.extend(granted(spec, "/grants/read", workdir, &home)?);
    read.extend(granted(spec, "/grants/credentials", workdir, &home)?);
    write.extend(granted(spec, "/grants/write", workdir, &home)?);
    deny.extend(granted(spec, "/grants/deny", workdir, &home)?);

    Ok(Files {
        read: existing(read),
        write: existing(write),
        deny: existing(deny),
    })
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

/// Files for one launch, outside every path the agent can reach: the settings,
/// the runtime's sockets and the empty directory it starts in. The name is short
/// because a unix socket path is limited to about 100 bytes, and fixed for one
/// session and home so that the next launch replaces it.
struct State {
    root: PathBuf,
}

impl State {
    fn create(workdir: &Path, write: &[PathBuf]) -> Result<Self, String> {
        let mut digest = Sha256::new();
        digest.update(workdir.as_os_str().as_bytes());
        for path in write {
            digest.update([0]);
            digest.update(path.as_os_str().as_bytes());
        }
        let name: String = digest
            .finalize()
            .iter()
            .take(8)
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let root = PathBuf::from("/tmp").join(format!("tightbeam-sandbox-{name}"));

        match fs::remove_dir_all(&root) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("could not replace {}: {error}", root.display())),
        }
        for directory in [root.clone(), root.join("run"), root.join("cwd")] {
            fs::DirBuilder::new()
                .mode(0o700)
                .create(&directory)
                .map_err(|error| format!("could not create {}: {error}", directory.display()))?;
        }
        Ok(Self { root })
    }
}

fn settings(spec: &Spec, host: &host::Host, files: Files, state: &State) -> Result<Value, String> {
    let mut read = files.read;
    read.extend(existing(vec![state.root.join("run")]));
    // The runtime shows a writable path inside a hidden one only if it is
    // readable too.
    read.extend(files.write.iter().cloned());

    let mut deny = vec![PathBuf::from("/")];
    deny.extend(files.deny);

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
            "denyWrite": [],
        }),
    );
    host.configure(&mut settings);
    Ok(Value::Object(settings))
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
