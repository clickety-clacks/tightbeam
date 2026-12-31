//! Working-tree observation for `run --witness`.
//!
//! The supervisor observes the repository that holds the command's measured
//! working directory once before the command starts and once after it exits.
//! Each observation is what git reported at that moment, run with the
//! caller's environment so it sees the repository the command sees. The pair
//! is two observations, never a snapshot: the supervisor does not control the
//! files between them, so an unchanged pair does not prove what the command
//! read.
//!
//! Observing writes nothing: git runs without optional locks and without a
//! filesystem monitor, so it neither refreshes the index nor starts helpers.
//! git starts in the command's own directory descriptor and untracked files
//! are read relative to a root descriptor reached from it, so a pathname that
//! now names another directory cannot change what is observed.

use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::ffi::{CString, OsStr};
use std::fs::File;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};

/// What each observed category covers.
fn coverage() -> Value {
    json!({
        // Working-tree content of tracked files, as git's diff against the index.
        "tracked": "content",
        // Index entries and their difference from the commit.
        "staged": "content",
        // Paths, kinds and bytes of untracked files git does not ignore.
        "untracked": "content",
        // Ignored paths are counted; their contents are not read.
        "ignored": "count",
        // Submodule commits are in the index digest; nested working trees are
        // counted and not read.
        "nested": "count"
    })
}

/// Observe the working tree that holds `cwd`, the same directory descriptor
/// the command runs in. No pathname decides which directory is observed.
pub fn observe(cwd: RawFd, env: &[Vec<u8>]) -> Value {
    let observed_at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or(0);
    let mut observation = match observe_repository(cwd, env) {
        Ok(observation) => observation,
        Err(Absent::NoWorkingTree) => json!({"state": "no_working_tree"}),
        Err(Absent::Unavailable(reason)) => json!({"state": "unavailable", "reason": reason}),
    };
    observation["observedAt"] = json!(observed_at);
    observation
}

enum Absent {
    NoWorkingTree,
    Unavailable(String),
}

/// git run from a directory descriptor: the child changes into it before exec.
struct Git<'a> {
    dir: RawFd,
    env: &'a [Vec<u8>],
}

impl Git<'_> {
    fn run(&self, args: &[&str]) -> Result<(bool, Vec<u8>), Absent> {
        let mut command = Command::new("git");
        command.env_clear();
        for entry in self.env {
            if let Some(split) = entry.iter().position(|byte| *byte == b'=') {
                command.env(
                    OsStr::from_bytes(&entry[..split]),
                    OsStr::from_bytes(&entry[split + 1..]),
                );
            }
        }
        let dir = self.dir;
        unsafe {
            command.pre_exec(move || {
                if libc::fchdir(dir) == -1 {
                    Err(std::io::Error::last_os_error())
                } else {
                    Ok(())
                }
            });
        }
        let output = command
            .env("GIT_OPTIONAL_LOCKS", "0")
            .args(["-c", "core.fsmonitor=false", "-c", "core.quotePath=false"])
            .args(args)
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .stdout(Stdio::piped())
            .output()
            .map_err(|error| Absent::Unavailable(format!("git could not run: {error}")))?;
        Ok((output.status.success(), output.stdout))
    }

    fn require(&self, args: &[&str]) -> Result<Vec<u8>, Absent> {
        match self.run(args)? {
            (true, output) => Ok(output),
            (false, _) => Err(Absent::Unavailable(format!(
                "git {} failed",
                args.join(" ")
            ))),
        }
    }
}

const DIFF: &[&str] = &[
    "--binary",
    "--full-index",
    "--no-color",
    "--no-ext-diff",
    "--no-textconv",
    "--no-renames",
    "--no-relative",
    "--ignore-submodules=none",
];

fn observe_repository(cwd: RawFd, env: &[Vec<u8>]) -> Result<Value, Absent> {
    let git = Git { dir: cwd, env };
    // Only git's own answer "false" observes that there is no working tree.
    // A refusal (outside any repository, an unsafe or unreadable repository,
    // a bad GIT_DIR) is a git failure, not an observation.
    match git.run(&["rev-parse", "--is-inside-work-tree"])? {
        (true, output) if line(&output) == b"true" => {}
        (true, output) if line(&output) == b"false" => return Err(Absent::NoWorkingTree),
        _ => {
            return Err(Absent::Unavailable(
                "git rev-parse --is-inside-work-tree failed".into(),
            ));
        }
    }
    let root_name = String::from_utf8(
        line(&git.require(&["rev-parse", "--show-toplevel"])?).to_vec(),
    )
    .map_err(|_| Absent::Unavailable("the repository root is not UTF-8".into()))?;
    // The root is reached from the command's own directory, not by its name.
    let up = line(&git.require(&["rev-parse", "--show-cdup"])?).to_vec();
    let root = open_directory_at(cwd, if up.is_empty() { b"." } else { &up })?;

    // An unborn branch has no commit yet.
    let commit = match git.run(&["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])? {
        (true, output) => String::from_utf8(line(&output).to_vec()).ok(),
        _ => None,
    };
    let repo = match git.run(&["config", "--get", "remote.origin.url"])? {
        (true, output) => String::from_utf8(line(&output).to_vec())
            .ok()
            .map(|url| without_credentials(&url)),
        _ => None,
    };

    // Whole-tree listings with root-relative names, whatever the subdirectory.
    let index = git.require(&["ls-files", "--stage", "-z", "--full-name", "--", ":/"])?;
    let index_entries = entries(&index);
    let submodules = index_entries
        .iter()
        .filter(|entry| entry.starts_with(b"160000 "))
        .count();
    let staged = git.require(&[&["diff", "--cached"][..], DIFF].concat())?;
    let tracked = git.require(&[&["diff"][..], DIFF].concat())?;
    let others = git.require(&[
        "ls-files",
        "--others",
        "--exclude-standard",
        "-z",
        "--full-name",
        "--",
        ":/",
    ])?;
    let ignored = git.require(&[
        "ls-files",
        "--others",
        "--ignored",
        "--exclude-standard",
        "--directory",
        "-z",
        "--full-name",
        "--",
        ":/",
    ])?;

    // git lists a nested repository it does not track as one directory entry.
    let (nested, untracked): (Vec<&[u8]>, Vec<&[u8]>) = entries(&others)
        .into_iter()
        .partition(|path| path.ends_with(b"/"));

    Ok(json!({
        "state": "observed",
        "root": root_name,
        "repo": repo,
        "commit": commit,
        "index": {"entries": index_entries.len(), "sha256": sha256(&index)},
        "staged": {"changed": !staged.is_empty(), "sha256": sha256(&staged)},
        "tracked": {"changed": !tracked.is_empty(), "sha256": sha256(&tracked)},
        "untracked": untracked_files(root.as_raw_fd(), &untracked),
        "ignored": {"entries": entries(&ignored).len()},
        "nested": {"submodules": submodules, "repositories": nested.len()},
        "coverage": coverage()
    }))
}

fn open_directory_at(dir: RawFd, path: &[u8]) -> Result<OwnedFd, Absent> {
    let path = CString::new(path)
        .map_err(|_| Absent::Unavailable("the repository root could not be named".into()))?;
    let fd = unsafe {
        libc::openat(
            dir,
            path.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if fd == -1 {
        return Err(Absent::Unavailable(format!(
            "the repository root could not be opened: {}",
            std::io::Error::last_os_error()
        )));
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Digest of every untracked path with its kind and bytes, each read relative
/// to the repository root descriptor. An entry that disappears or changes kind
/// while it is read makes the digest `unstable`; any other failure to read one
/// makes it `unreadable`. Either way there is no digest, never a guess.
fn untracked_files(root: RawFd, paths: &[&[u8]]) -> Value {
    let mut hasher = Sha256::new();
    hasher.update(b"tightbeam-untracked-v1\0");
    hasher.update((paths.len() as u64).to_be_bytes());
    for path in paths {
        hasher.update((path.len() as u64).to_be_bytes());
        hasher.update(path);
        if let Err(state) = hash_entry(root, path, &mut hasher) {
            return json!({"state": state, "files": paths.len(), "sha256": null});
        }
    }
    json!({
        "state": "complete",
        "files": paths.len(),
        "sha256": hex(&hasher.finalize())
    })
}

const UNSTABLE: &str = "unstable";
const UNREADABLE: &str = "unreadable";

/// The entry vanished or is no longer the kind it was: `unstable`.
fn failure(error: std::io::Error) -> &'static str {
    match error.raw_os_error() {
        Some(libc::ENOENT) | Some(libc::ENOTDIR) | Some(libc::ELOOP) | Some(libc::EINVAL) => {
            UNSTABLE
        }
        _ => UNREADABLE,
    }
}

fn hash_entry(root: RawFd, path: &[u8], hasher: &mut Sha256) -> Result<(), &'static str> {
    let name = CString::new(path).map_err(|_| UNREADABLE)?;
    let mut seen: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstatat(root, name.as_ptr(), &mut seen, libc::AT_SYMLINK_NOFOLLOW) } != 0 {
        return Err(failure(std::io::Error::last_os_error()));
    }
    match seen.st_mode & libc::S_IFMT {
        libc::S_IFLNK => {
            let target = read_link_at(root, &name)?;
            hasher.update(b"l");
            hasher.update((target.len() as u64).to_be_bytes());
            hasher.update(&target);
        }
        libc::S_IFREG => {
            // Never follow a link or block on a FIFO swapped in since fstatat.
            let fd = unsafe {
                libc::openat(
                    root,
                    name.as_ptr(),
                    libc::O_RDONLY
                        | libc::O_NOFOLLOW
                        | libc::O_NONBLOCK
                        | libc::O_NOCTTY
                        | libc::O_CLOEXEC,
                )
            };
            if fd == -1 {
                return Err(failure(std::io::Error::last_os_error()));
            }
            let mut file = unsafe { File::from_raw_fd(fd) };
            let mut opened: libc::stat = unsafe { std::mem::zeroed() };
            if unsafe { libc::fstat(fd, &mut opened) } != 0 {
                return Err(UNREADABLE);
            }
            if opened.st_mode & libc::S_IFMT != libc::S_IFREG
                || opened.st_dev != seen.st_dev
                || opened.st_ino != seen.st_ino
            {
                return Err(UNSTABLE);
            }
            let mut content = Sha256::new();
            let length = std::io::copy(&mut file, &mut content).map_err(|_| UNREADABLE)?;
            hasher.update(b"f");
            hasher.update(length.to_be_bytes());
            hasher.update(content.finalize());
        }
        // A FIFO, socket or device is never opened: reading it could block or
        // consume what the command left.
        libc::S_IFIFO => hasher.update(b"p"),
        _ => hasher.update(b"o"),
    }
    Ok(())
}

fn read_link_at(dir: RawFd, name: &CString) -> Result<Vec<u8>, &'static str> {
    let mut buffer = vec![0_u8; 4096];
    loop {
        let length = unsafe {
            libc::readlinkat(
                dir,
                name.as_ptr(),
                buffer.as_mut_ptr().cast(),
                buffer.len(),
            )
        };
        if length < 0 {
            return Err(failure(std::io::Error::last_os_error()));
        }
        let length = length as usize;
        if length < buffer.len() {
            buffer.truncate(length);
            return Ok(buffer);
        }
        buffer.resize(buffer.len() * 2, 0);
    }
}

fn entries(output: &[u8]) -> Vec<&[u8]> {
    output
        .split(|byte| *byte == 0)
        .filter(|entry| !entry.is_empty())
        .collect()
}

/// git's one-line answer without its record terminator. Nothing else is
/// trimmed: a trailing space is part of a name.
fn line(output: &[u8]) -> &[u8] {
    output.strip_suffix(b"\n").unwrap_or(output)
}

/// A remote label never carries the user information of a URL, which can hold
/// a credential.
fn without_credentials(url: &str) -> String {
    match url.split_once("://") {
        Some((scheme, rest)) => {
            let authority_end = rest.find('/').unwrap_or(rest.len());
            match rest[..authority_end].rfind('@') {
                Some(at) => format!("{scheme}://{}", &rest[at + 1..]),
                None => url.to_string(),
            }
        }
        None => url.to_string(),
    }
}

fn sha256(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}
