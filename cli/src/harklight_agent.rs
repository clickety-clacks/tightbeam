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

/// Returns only when the Agent could not be started.
pub fn run(args: &[String]) -> String {
    match program() {
        Ok(program) => {
            let error = Command::new(&program).args(args).exec();
            format!("{}: {error}", program.display())
        }
        Err(error) => error,
    }
}
