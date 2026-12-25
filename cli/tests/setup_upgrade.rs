#![cfg(unix)]

// Runs the upgrade in setup.mjs against a real database, with the service
// manager and the gateway's HTTP answers replaced.

use std::process::Command;

#[test]
fn upgrade_replaces_the_build_or_puts_the_old_one_back() {
    let output = Command::new("node")
        .arg(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/setup_upgrade.mjs"
        ))
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
