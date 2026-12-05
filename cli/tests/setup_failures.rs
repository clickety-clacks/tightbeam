#![cfg(unix)]

use std::process::Command;

#[test]
fn setup_failure_diagnostics_keep_safe_causes() {
    let output = Command::new("node")
        .arg(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/setup_failures.mjs"
        ))
        .env("SETUP_TEST_CLI", env!("CARGO_BIN_EXE_tightbeam"))
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
