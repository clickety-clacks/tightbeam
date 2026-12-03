use std::fs;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn malformed_session_marker_reports_safe_decode_context_on_stderr() {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let directory =
        std::env::temp_dir().join(format!("tightbeam-marker-{}-{nonce}", std::process::id()));
    fs::create_dir(&directory).unwrap();
    fs::write(
        directory.join(".tightbeam-session"),
        r#"{"token":"synthetic-marker-secret", broken}"#,
    )
    .unwrap();

    let result = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["identity", "current"])
        .current_dir(&directory)
        .output();
    fs::remove_dir_all(directory).unwrap();
    let output = result.unwrap();

    let stderr = String::from_utf8(output.stderr).unwrap();
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    assert!(stderr.contains("Session marker JSON decode failed (Syntax): invalid JSON at line 1"));
    assert!(stderr.contains("malformed session marker"));
    assert!(!stderr.contains("synthetic-marker-secret"));
}
