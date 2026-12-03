use std::fs;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn probe_is_silent_and_read_only_for_fresh_existing_and_completed_installs() {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "tightbeam-first-run-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir(&base).unwrap();
    let probe = |pending| {
        let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
            .args(["onboard", "--first-run", "--check"])
            .env("TIGHTBEAM_BASE_DIR", &base)
            .output()
            .unwrap();
        assert_eq!(output.status.success(), pending);
        assert!(output.stdout.is_empty() && output.stderr.is_empty());
    };
    probe(true);
    assert!(fs::read_dir(&base).unwrap().next().is_none());
    let database = rusqlite::Connection::open(base.join("state.db")).unwrap();
    database
        .execute_batch(
            "CREATE TABLE org_settings (key TEXT PRIMARY KEY, value TEXT);
         CREATE TABLE sessions (sessionKey TEXT, ownerUserId TEXT, state TEXT);",
        )
        .unwrap();
    probe(false);
    database
        .execute(
            "INSERT INTO org_settings VALUES ('first-run-tour', 'pending')",
            [],
        )
        .unwrap();
    probe(true);
    fs::write(base.join("first-run-onboarding.done"), b"").unwrap();
    probe(false);
    fs::remove_dir_all(base).unwrap();
}

#[test]
fn probe_reports_corrupt_database_without_exposing_the_installation_path() {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "private-first-run-installation-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir(&base).unwrap();
    fs::write(base.join("state.db"), b"private-invalid-database").unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["onboard", "--first-run", "--check"])
        .env("TIGHTBEAM_BASE_DIR", &base)
        .output()
        .unwrap();
    fs::remove_dir_all(base).unwrap();

    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    let warning = String::from_utf8(output.stderr).unwrap();
    assert!(warning.contains("could not read bootstrap receipt (NotADatabase)"));
    assert!(!warning.contains("private-"));
}
