// `tightbeam harklight-agent <args>` replaces this process with the Harklight
// Agent that belongs to this Tightbeam.
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

/// Set by `packaging/assemble.sh`. A packaged CLI never looks on PATH.
pub const BUNDLED: bool = option_env!("TIGHTBEAM_BUNDLED_HARKLIGHT_AGENT").is_some();

/// The Agent beside a CLI at `<root>/bin/tightbeam`: the package root, or a
/// base directory the gateway or assimilation copied both into.
pub fn bundled_path(cli: &Path) -> Option<PathBuf> {
    Some(cli.parent()?.parent()?.join("libexec/harklight-agent"))
}

/// This installation's Agent. `cli` may be a command link, which macOS
/// reports unresolved as the current executable.
pub fn local_bundled_agent(cli: &Path) -> Result<PathBuf, String> {
    let cli = std::fs::canonicalize(cli).map_err(|error| error.to_string())?;
    match bundled_path(&cli) {
        Some(path) if path.is_file() => Ok(path),
        path => Err(format!(
            "Tightbeam's bundled Harklight Agent is missing: {}",
            path.unwrap_or(cli).display()
        )),
    }
}

fn program() -> Result<PathBuf, String> {
    if !BUNDLED {
        return Ok(PathBuf::from("harklight-agent"));
    }
    let cli = std::env::current_exe().map_err(|error| error.to_string())?;
    local_bundled_agent(&cli)
}

/// With no identity directory configured by environment or flag, target the
/// same directories the gateway uses, under its base directory.
fn use_own_directories(command: &mut Command, args: &[String]) -> Result<(), String> {
    let flagged = args
        .iter()
        .any(|arg| arg == "--identity-dir" || arg.starts_with("--identity-dir="));
    if flagged || std::env::var_os("HARKLIGHT_IDENTITY_DIR").is_some() {
        return Ok(());
    }
    // The CLI copy in a base directory belongs to that organization.
    let base = match std::env::var_os("TIGHTBEAM_BASE_DIR") {
        Some(base) => PathBuf::from(base),
        None => {
            let cli = std::env::current_exe()
                .and_then(std::fs::canonicalize)
                .map_err(|error| error.to_string())?;
            cli.parent()
                .and_then(Path::parent)
                .filter(|parent| parent.join("gateway.json").is_file())
                .map_or_else(crate::base_dir::resolve, Path::to_owned)
        }
    };
    let root = base.join("harklight");
    command.env("HARKLIGHT_IDENTITY_DIR", root.join("identity"));
    if std::env::var_os("HARKLIGHT_AGENT_STATE_DIR").is_none() {
        command.env("HARKLIGHT_AGENT_STATE_DIR", root.join("state"));
    }
    Ok(())
}

/// The Harklight API version this Tightbeam speaks, the same file the gateway
/// reads. The Agent declares it on every request, so a newer Agent still
/// reads and writes the shape this release's guidance describes.
pub const API_VERSION: &str = include_str!("../../priv/harklight-api-version").trim_ascii();

/// Returns only when the Agent could not be started.
pub fn run(args: &[String]) -> String {
    match program() {
        Ok(program) => {
            let mut command = Command::new(&program);
            command.env("HARKLIGHT_API_VERSION", API_VERSION);
            command.env("HARKLIGHT_HARNESS", "tightbeam");
            if let Err(error) = use_own_directories(&mut command, args) {
                return error;
            }
            let error = command.args(args).exec();
            format!("{}: {error}", program.display())
        }
        Err(error) => error,
    }
}
