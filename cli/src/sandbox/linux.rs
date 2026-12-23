//! Archetype sandboxes on Linux.

use std::ffi::OsStr;
use std::path::PathBuf;

use super::{Environment, Launch};
use serde_json::{Map, Value};

pub const SYSTEM_READ_PATHS: &[&str] = &[];

/// Whether the sandbox has a loopback apart from the host's, so that a granted
/// loopback port has to be brought inside.
pub const OWN_LOOPBACK: bool = false;

pub struct Host;

pub fn check(_search: Option<&OsStr>) -> Result<Host, String> {
    Err("sandboxed archetypes are not supported on Linux yet".into())
}

impl Host {
    pub fn read_paths(&self) -> Vec<PathBuf> {
        Vec::new()
    }

    /// Finish the settings, and change the environment, for this system.
    pub fn configure(
        &self,
        _settings: &mut Map<String, Value>,
        _environment: &mut Environment,
        _launch: &Launch,
    ) -> Result<(), String> {
        Ok(())
    }
}
