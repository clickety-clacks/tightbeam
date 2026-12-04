use std::fs;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn malformed_credential_reports_only_the_decoder_category() {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let directory =
        std::env::temp_dir().join(format!("tightbeam-capacity-{}-{nonce}", std::process::id()));
    fs::create_dir(&directory).unwrap();
    let credential = directory.join("private-credential-path");
    fs::write(&credential, b"[private-account-marker]").unwrap();

    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["capacity-probe", "openai"])
        .arg(&credential)
        .output()
        .unwrap();
    fs::remove_dir_all(directory).unwrap();

    assert!(output.status.success());
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        result,
        serde_json::json!({"error": {"code": "CREDENTIAL_REJECTED"}})
    );
    let warning = String::from_utf8(output.stderr).unwrap();
    assert_eq!(
        warning.trim(),
        "capacity probe: invalid credential JSON (Syntax)"
    );
}
