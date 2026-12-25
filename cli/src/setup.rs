use std::os::unix::process::CommandExt;
use std::process::Command;

pub fn run(args: &[String]) -> Result<i32, String> {
    let exe = std::env::current_exe()
        .and_then(std::fs::canonicalize)
        .map_err(|error| error.to_string())?;
    // Setup replaces this process instead of running under it: Ctrl-C at a
    // provider's sign-in reaches the whole foreground job, and setup keeps
    // running to skip that provider, so nothing may sit above it to die and
    // leave it behind without the terminal.
    let error = Command::new("node")
        .args(["--input-type=module", "-e", include_str!("setup.mjs"), "--"])
        .arg(exe)
        .arg(crate::harnesses::PACKAGED_REGISTRY)
        .arg(include_str!("../../priv/antigravity/releases.json"))
        .arg(include_str!("../../priv/antigravity/target_runtime.py"))
        .args(args)
        .exec();
    Err(format!("Setup needs Node.js 24 or later on PATH: {error}"))
}
