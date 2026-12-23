//! Keeps the sign-in in a sandboxed session's private home in step with the
//! account's. A harness renews its sign-in by rewriting its file, and a renewal
//! can end the previous one, so each side has to see the other's promptly.
//!
//! This runs outside the sandbox beside the runtime and ends with it. The agent
//! can write its private home, so nothing in there is followed or trusted beyond
//! being a sign-in file.

use std::ffi::{CString, OsStr};
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

const INTERVAL: Duration = Duration::from_millis(250);
const MAXIMUM_BYTES: u64 = 1024 * 1024;

pub struct Pair {
    /// The file's path within the private home.
    pub inside: PathBuf,
    /// The account's own file.
    pub outside: PathBuf,
}

/// What identifies one version of a file without reading it.
type Version = (u64, i64, i64, u64);

struct Watched {
    pair: Pair,
    known: Vec<u8>,
    inside: Option<Version>,
    outside: Option<Version>,
}

/// Start the keeper, which ends when this process, by then the sandbox, does.
pub fn keep(home: &Path, pairs: Vec<Pair>) -> Result<(), String> {
    let home = File::open(home).map_err(|error| format!("{}: {error}", home.display()))?;
    let mut watched: Vec<Watched> = pairs
        .into_iter()
        // An account home can hold its sign-in through a link of the user's.
        .filter_map(|mut pair| {
            pair.outside = pair.outside.canonicalize().ok()?;
            Some(Watched {
                known: read_inside(&home, &pair.inside).ok()?.1,
                pair,
                inside: None,
                outside: None,
            })
        })
        .collect();
    if watched.is_empty() {
        return Ok(());
    }

    let sandbox = std::process::id() as libc::pid_t;
    // This process has one thread, so the child may go on running Rust.
    match unsafe { libc::fork() } {
        -1 => Err(format!(
            "could not keep the sign-in in step: {}",
            io::Error::last_os_error()
        )),
        0 => {
            // The gateway reads the harness's output until it ends, and a stop
            // reaches this process too: it leaves after one last look.
            if let Ok(null) = File::options().read(true).write(true).open("/dev/null") {
                for stream in 0..=2 {
                    unsafe { libc::dup2(null.as_raw_fd(), stream) };
                }
            }
            for signal in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
                unsafe { libc::signal(signal, libc::SIG_IGN) };
            }
            loop {
                let ended = unsafe { libc::getppid() } != sandbox;
                for file in &mut watched {
                    file.step(&home);
                }
                if ended {
                    std::process::exit(0);
                }
                std::thread::sleep(INTERVAL);
            }
        }
        _ => Ok(()),
    }
}

impl Watched {
    fn step(&mut self, home: &File) {
        // A sandboxed renewal first: it may have ended the account's sign-in.
        if let Ok((version, bytes)) = read_inside(home, &self.pair.inside)
            && self.inside != Some(version)
        {
            if bytes != self.known
                && serde_json::from_slice::<serde_json::Map<_, _>>(&bytes).is_ok()
            {
                if write_outside(&self.pair.outside, &bytes).is_err() {
                    return;
                }
                self.known = bytes;
            }
            self.inside = Some(version);
        }
        if let Ok((version, bytes)) = read_file(
            File::options()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(&self.pair.outside),
        ) && self.outside != Some(version)
        {
            // Half of a file being rewritten in place is not a sign-in.
            if bytes != self.known && !bytes.is_empty() {
                if write_inside(home, &self.pair.inside, &bytes).is_err() {
                    return;
                }
                self.known = bytes;
            }
            self.outside = Some(version);
        }
    }
}

fn read_file(file: io::Result<File>) -> io::Result<(Version, Vec<u8>)> {
    let file = file?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.len() > MAXIMUM_BYTES {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut bytes = Vec::new();
    file.take(MAXIMUM_BYTES).read_to_end(&mut bytes)?;
    let version = (meta.ino(), meta.mtime(), meta.mtime_nsec(), meta.len());
    Ok((version, bytes))
}

fn write_outside(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let staged = path.with_extension(format!("sandbox-{}", std::process::id()));
    let written = File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&staged)
        .and_then(|mut file| file.write_all(bytes).and_then(|()| file.sync_all()))
        .and_then(|()| std::fs::rename(&staged, path));
    if written.is_err() {
        let _ = std::fs::remove_file(&staged);
    }
    written
}

fn read_inside(home: &File, path: &Path) -> io::Result<(Version, Vec<u8>)> {
    let (folder, name) = folder_of(home, path)?;
    let flags = libc::O_RDONLY | libc::O_NONBLOCK;
    read_file(open_at(&folder, name, flags, 0).map(File::from))
}

fn write_inside(home: &File, path: &Path, bytes: &[u8]) -> io::Result<()> {
    let (folder, name) = folder_of(home, path)?;
    let staged = format!(".sign-in-{}", std::process::id());
    let staged = OsStr::new(&staged);
    let staged_name = c_name(staged)?;
    unsafe { libc::unlinkat(folder.as_raw_fd(), staged_name.as_ptr(), 0) };
    let flags = libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL;
    File::from(open_at(&folder, staged, flags, 0o600)?).write_all(bytes)?;
    let renamed = unsafe {
        libc::renameat(
            folder.as_raw_fd(),
            staged_name.as_ptr(),
            folder.as_raw_fd(),
            c_name(name)?.as_ptr(),
        )
    };
    if renamed == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// Open the folder a file is in, one real folder at a time from the home.
fn folder_of<'a>(home: &File, path: &'a Path) -> io::Result<(OwnedFd, &'a OsStr)> {
    let name = path.file_name().ok_or(io::ErrorKind::InvalidInput)?;
    let mut folder = OwnedFd::from(home.try_clone()?);
    for part in path.parent().into_iter().flat_map(Path::components) {
        let Component::Normal(part) = part else {
            return Err(io::ErrorKind::InvalidInput.into());
        };
        folder = open_at(&folder, part, libc::O_RDONLY | libc::O_DIRECTORY, 0)?;
    }
    Ok((folder, name))
}

fn open_at(folder: &OwnedFd, name: &OsStr, flags: i32, mode: libc::c_uint) -> io::Result<OwnedFd> {
    let flags = flags | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let name = c_name(name)?;
    let fd = unsafe { libc::openat(folder.as_raw_fd(), name.as_ptr(), flags, mode) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn c_name(name: &OsStr) -> io::Result<CString> {
    Ok(CString::new(name.as_bytes())?)
}
