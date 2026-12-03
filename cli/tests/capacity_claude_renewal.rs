use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;

#[test]
fn native_claude_renewal_requires_a_writer_and_runs_once_in_the_account_home() {
    let root =
        std::env::temp_dir().join(format!("tightbeam-claude-renewal-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let home = fs::canonicalize(root.join(".")).unwrap();
    let vendor = home.join("claude-fixture");
    fs::write(
        &vendor,
        r#"#!/bin/sh
set -eu
test "$#" -eq 2
test "$1" = auth
test "$2" = status
test "$PWD" = "$CLAUDE_CONFIG_DIR"
test -z "${CLAUDE_CODE_OAUTH_TOKEN+x}"
test -z "${ANTHROPIC_API_KEY+x}"
test -z "${ANTHROPIC_AUTH_TOKEN+x}"
printf 'once\n' >> marker
printf 'private stdout\n'
printf 'private stderr\n' >&2
"#,
    )
    .unwrap();
    fs::set_permissions(&vendor, fs::Permissions::from_mode(0o700)).unwrap();

    let cli = env!("CARGO_BIN_EXE_tightbeam");
    let renewal = ["capacity-probe", "--renew-claude"];
    let direct = Command::new(cli)
        .args(renewal)
        .arg(&home)
        .arg(&vendor)
        .env_remove("TIGHTBEAM_ACCOUNT_WRITER_FD")
        .output()
        .unwrap();
    assert!(!direct.status.success());
    assert!(!home.join("marker").exists());

    let receipt = home.join("lease.done");
    let locked = Command::new(cli)
        .arg("harness-exec")
        .arg(home.join("lease.identity"))
        .args(["synthetic-lease", "--writer-lock"])
        .arg(home.join("lease.lock"))
        .arg("--writer-receipt")
        .arg(&receipt)
        .args(["--", cli])
        .args(renewal)
        .arg(&home)
        .arg(&vendor)
        .env("CLAUDE_CODE_OAUTH_TOKEN", "synthetic-env-value")
        .env("ANTHROPIC_API_KEY", "synthetic-env-value")
        .env("ANTHROPIC_AUTH_TOKEN", "synthetic-env-value")
        .output()
        .unwrap();
    assert!(locked.status.success());
    assert!(locked.stdout.is_empty());
    assert!(locked.stderr.is_empty());
    assert_eq!(fs::read_to_string(home.join("marker")).unwrap(), "once\n");
    assert_eq!(
        fs::read_to_string(receipt).unwrap(),
        "tightbeam-account-writer-v1\tsynthetic-lease\t0\n"
    );
    fs::remove_dir_all(root).unwrap();
}
