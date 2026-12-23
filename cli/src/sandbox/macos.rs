//! Archetype sandboxes on macOS.

use std::ffi::OsStr;
use std::path::PathBuf;

use serde_json::{Map, Value};

pub const SYSTEM_READ_PATHS: &[&str] = &[];

/// Whether the sandbox has a loopback apart from the host's, so that a granted
/// loopback port has to be brought inside.
pub const OWN_LOOPBACK: bool = false;

pub struct Host;

pub fn check(_search: Option<&OsStr>) -> Result<Host, String> {
    Err("sandboxed archetypes are not supported on macOS yet".into())
}

impl Host {
    pub fn read_paths(&self) -> Vec<PathBuf> {
        Vec::new()
    }

    pub fn configure(&self, _settings: &mut Map<String, Value>) {}
}
