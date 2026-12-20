use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;

#[test]
fn native_claude_renewal_requires_a_writer_and_runs_in_the_account_home() {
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
test "$PWD" = "$CLAUDE_CONFIG_DIR"
test -z "${CLAUDE_CODE_OAUTH_TOKEN+x}"
test -z "${ANTHROPIC_API_KEY+x}"
test -z "${ANTHROPIC_AUTH_TOKEN+x}"
printf '%s %s\n' "$1" "$2" >> marker
test ! -e signed-out || test "$1" != auth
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

    let invalid = Command::new(cli)
        .args(renewal)
        .arg(&home)
        .arg(&vendor)
        .env("TIGHTBEAM_ACCOUNT_WRITER_FD", "private-descriptor")
        .output()
        .unwrap();
    assert_eq!(invalid.status.code(), direct.status.code());
    assert!(invalid.stdout.is_empty());
    let invalid_stderr = String::from_utf8(invalid.stderr).unwrap();
    assert!(invalid_stderr.contains("Claude renewal: invalid writer descriptor"));
    assert!(!invalid_stderr.contains("private-descriptor"));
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
    assert_eq!(
        fs::read_to_string(home.join("marker")).unwrap(),
        "plugin list\nauth status\n"
    );
    assert_eq!(
        fs::read_to_string(receipt).unwrap(),
        "tightbeam-account-writer-v1\tsynthetic-lease\t0\n"
    );

    // Claude exits 0 from the renewal itself even when it was refused.
    fs::write(home.join("signed-out"), "").unwrap();
    let refused = Command::new(cli)
        .arg("harness-exec")
        .arg(home.join("refused.identity"))
        .args(["synthetic-refused", "--writer-lock"])
        .arg(home.join("lease.lock"))
        .arg("--writer-receipt")
        .arg(home.join("refused.done"))
        .args(["--", cli])
        .args(renewal)
        .arg(&home)
        .arg(&vendor)
        .output()
        .unwrap();
    assert_eq!(refused.status.code(), Some(1));
    assert!(refused.stdout.is_empty());
    assert_eq!(
        String::from_utf8(refused.stderr).unwrap(),
        "Claude renewal: signed out\n"
    );

    let denied = home.join("private-denied-binary");
    fs::write(&denied, "#!/bin/sh\nexit 99\n").unwrap();
    fs::set_permissions(&denied, fs::Permissions::from_mode(0o600)).unwrap();
    for (case, binary, diagnostic) in [
        (
            "missing",
            home.join("private-missing-binary"),
            "spawn executable missing",
        ),
        ("denied", denied, "spawn permission denied"),
    ] {
        let lease = format!("synthetic-{case}");
        let receipt = home.join(format!("{case}.done"));
        let failed = Command::new(cli)
            .arg("harness-exec")
            .arg(home.join(format!("{case}.identity")))
            .args([&lease, "--writer-lock"])
            .arg(home.join("lease.lock"))
            .arg("--writer-receipt")
            .arg(&receipt)
            .args(["--", cli])
            .args(renewal)
            .arg(&home)
            .arg(&binary)
            .output()
            .unwrap();
        assert_eq!(failed.status.code(), direct.status.code());
        assert!(failed.stdout.is_empty());
        let failed_stderr = String::from_utf8(failed.stderr).unwrap();
        assert!(
            failed_stderr
                .lines()
                .any(|line| line == format!("Claude renewal: {diagnostic}"))
        );
        assert!(failed_stderr.contains("Claude credential renewal did not complete"));
        assert!(!failed_stderr.contains(binary.to_str().unwrap()));
        assert_eq!(
            fs::read_to_string(receipt).unwrap(),
            format!("tightbeam-account-writer-v1\t{lease}\t1\n")
        );
    }
    fs::remove_dir_all(root).unwrap();
}
