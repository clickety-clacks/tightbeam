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

use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::ffi::OsStr;
use std::fs::File;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::FileTypeExt;
use std::path::{Path, PathBuf};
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

pub fn observe(cwd: &str, env: &[Vec<u8>]) -> Value {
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

struct Git<'a> {
    dir: &'a Path,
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
        let output = command
            .env("GIT_OPTIONAL_LOCKS", "0")
            .args(["-c", "core.fsmonitor=false", "-c", "core.quotePath=false"])
            .args(args)
            .current_dir(self.dir)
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
    "--ignore-submodules=none",
];

fn observe_repository(cwd: &str, env: &[Vec<u8>]) -> Result<Value, Absent> {
    let here = Git {
        dir: Path::new(cwd),
        env,
    };
    match here.run(&["rev-parse", "--is-inside-work-tree"])? {
        (true, output) if trimmed(&output) == "true" => {}
        _ => return Err(Absent::NoWorkingTree),
    }
    let root = PathBuf::from(OsStr::from_bytes(trimmed_bytes(
        &here.require(&["rev-parse", "--show-toplevel"])?,
    )));
    let git = Git { dir: &root, env };

    // An unborn branch has no commit yet.
    let commit = match git.run(&["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])? {
        (true, output) => Some(trimmed(&output)),
        _ => None,
    };
    let repo = match git.run(&["config", "--get", "remote.origin.url"])? {
        (true, output) => Some(without_credentials(&trimmed(&output))),
        _ => None,
    };

    let index = git.require(&["ls-files", "--stage", "-z"])?;
    let index_entries = entries(&index);
    let submodules = index_entries
        .iter()
        .filter(|entry| entry.starts_with(b"160000 "))
        .count();
    let staged = git.require(&[&["diff", "--cached"][..], DIFF].concat())?;
    let tracked = git.require(&[&["diff"][..], DIFF].concat())?;
    let others = git.require(&["ls-files", "--others", "--exclude-standard", "-z"])?;
    let ignored = git.require(&[
        "ls-files",
        "--others",
        "--ignored",
        "--exclude-standard",
        "--directory",
        "-z",
    ])?;

    // git lists a nested repository it does not track as one directory entry.
    let (nested, untracked): (Vec<&[u8]>, Vec<&[u8]>) = entries(&others)
        .into_iter()
        .partition(|path| path.ends_with(b"/"));

    Ok(json!({
        "state": "observed",
        "root": root.to_string_lossy(),
        "repo": repo,
        "commit": commit,
        "index": {"entries": index_entries.len(), "sha256": sha256(&index)},
        "staged": {"changed": !staged.is_empty(), "sha256": sha256(&staged)},
        "tracked": {"changed": !tracked.is_empty(), "sha256": sha256(&tracked)},
        "untracked": untracked_files(&root, &untracked),
        "ignored": {"entries": entries(&ignored).len()},
        "nested": {"submodules": submodules, "repositories": nested.len()},
        "coverage": coverage()
    }))
}

/// Digest of every untracked path with its kind and bytes. A file that changes
/// kind or disappears while it is read makes the digest unstable, never a guess.
fn untracked_files(root: &Path, paths: &[&[u8]]) -> Value {
    let mut hasher = Sha256::new();
    hasher.update(b"tightbeam-untracked-v1\0");
    hasher.update((paths.len() as u64).to_be_bytes());
    for path in paths {
        hasher.update((path.len() as u64).to_be_bytes());
        hasher.update(path);
        let full = root.join(OsStr::from_bytes(path));
        let Ok(metadata) = std::fs::symlink_metadata(&full) else {
            return unstable(paths.len());
        };
        let kind = metadata.file_type();
        if kind.is_symlink() {
            let Ok(target) = std::fs::read_link(&full) else {
                return unstable(paths.len());
            };
            hasher.update(b"l");
            hasher.update((target.as_os_str().len() as u64).to_be_bytes());
            hasher.update(target.as_os_str().as_bytes());
        } else if kind.is_file() {
            let Ok(mut file) = File::open(&full) else {
                return unstable(paths.len());
            };
            let mut content = Sha256::new();
            let Ok(length) = std::io::copy(&mut file, &mut content) else {
                return unstable(paths.len());
            };
            hasher.update(b"f");
            hasher.update(length.to_be_bytes());
            hasher.update(content.finalize());
        } else {
            // A FIFO, socket or device is never opened: reading it could block
            // or consume what the command left.
            let tag: &[u8] = if kind.is_fifo() { b"p" } else { b"o" };
            hasher.update(tag);
        }
    }
    json!({
        "state": "complete",
        "files": paths.len(),
        "sha256": hex(&hasher.finalize())
    })
}

fn unstable(files: usize) -> Value {
    json!({"state": "unstable", "files": files, "sha256": null})
}

fn entries(output: &[u8]) -> Vec<&[u8]> {
    output
        .split(|byte| *byte == 0)
        .filter(|entry| !entry.is_empty())
        .collect()
}

fn trimmed_bytes(output: &[u8]) -> &[u8] {
    let end = output
        .iter()
        .rposition(|byte| !byte.is_ascii_whitespace())
        .map_or(0, |index| index + 1);
    &output[..end]
}

fn trimmed(output: &[u8]) -> String {
    String::from_utf8_lossy(trimmed_bytes(output)).into_owned()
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
