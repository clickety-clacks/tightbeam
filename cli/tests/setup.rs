#![cfg(unix)]

use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn setup_declines_and_dry_run_leave_the_plan_unapplied() {
    let suffix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let temporary =
        std::env::temp_dir().join(format!("tightbeam-setup-{}-{suffix}", std::process::id()));
    fs::create_dir(&temporary).unwrap();
    let base = temporary.join("org");
    let bin = temporary.join("bin");
    fs::create_dir(&bin).unwrap();
    let mutation = temporary.join("mutation");

    fn executable(file: &Path, script: &str) {
        fs::write(file, script).unwrap();
        fs::set_permissions(file, fs::Permissions::from_mode(0o755)).unwrap();
    }

    executable(
        &bin.join("systemctl"),
        "#!/bin/sh\ncase \"$2\" in\n  is-active|is-enabled) exit 1;;\n  show-environment) exit 0;;\nesac\nprintf mutation > \"$SETUP_TEST_MUTATION\"\nexit 1\n",
    );
    executable(
        &bin.join("launchctl"),
        "#!/bin/sh\nif [ \"$1\" = print ]; then\n  case \"$2\" in */com.tightbeam.*) exit 1;; esac\n  exit 0\nfi\nprintf mutation > \"$SETUP_TEST_MUTATION\"\nexit 1\n",
    );
    executable(&bin.join("codex"), "#!/bin/sh\nexit 0\n");
    let inherited = std::env::var_os("PATH").unwrap();
    let path =
        std::env::join_paths(std::iter::once(bin.clone()).chain(std::env::split_paths(&inherited)))
            .unwrap();

    for (arguments, answer, prompt) in [
        (vec!["--mode", "quick"], "no\n", true),
        (vec!["--mode", "quick"], "anything else\n", true),
        (vec!["--mode", "quick", "--dry-run"], "", false),
        (vec![], "quick\nno\n", true),
    ] {
        let mut child = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
            .arg("setup")
            .args(arguments)
            .env("HOME", &temporary)
            .env_remove("ANTHROPIC_API_KEY")
            .env_remove("OPENAI_API_KEY")
            .env("PATH", &path)
            .env("SETUP_TEST_MUTATION", &mutation)
            .env("TIGHTBEAM_BASE_DIR", &base)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(answer.as_bytes())
            .unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(
            stdout
                .lines()
                .any(|line| line.starts_with("- ") && line.contains("lighter isolation"))
        );
        assert_eq!(
            stdout.lines().any(|line| line == "Install yes or no"),
            prompt
        );
        // Declining says so, and says how to go ahead.
        assert_eq!(
            stdout.lines().last().is_some_and(|line| line
                .starts_with("Setup stopped without changing anything.")),
            prompt,
            "{stdout}"
        );
        // Without a terminal, a subscription user is told how to sign in.
        assert!(
            stdout.contains("run setup again in a terminal to sign in, or provide OPENAI_API_KEY"),
            "{stdout}"
        );
        assert!(!base.exists());
        assert!(!mutation.exists());
    }

    // "y" agrees to the plan. The packaged release is absent here, so setup
    // stops at the next step rather than at the question.
    for answer in ["y\n", "Y\n", "yes\n"] {
        let mut child = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
            .args(["setup", "--mode", "quick"])
            .env("HOME", &temporary)
            .env("PATH", &path)
            .env("SETUP_TEST_MUTATION", &mutation)
            .env("TIGHTBEAM_BASE_DIR", &base)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(answer.as_bytes())
            .unwrap();
        let output = child.wait_with_output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success(), "{answer:?}: {stderr}");
        assert!(
            stderr.contains("Setup needs the complete, verified Tightbeam release package."),
            "{answer:?}: {stderr}"
        );
        assert!(!mutation.exists());
    }

    #[cfg(any(target_os = "linux", all(target_os = "macos", target_arch = "aarch64")))]
    for (enabled, expect_native) in [("false", false), ("true", true)] {
        let result = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
            .args(["setup", "--mode", "quick", "--dry-run"])
            .env("HOME", &temporary)
            .env("PATH", &path)
            .env("TIGHTBEAM_BASE_DIR", &base)
            .env("SETUP_TEST_MUTATION", &mutation)
            .env("TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", enabled)
            .env_remove("TIGHTBEAM_ANTIGRAVITY_CLI")
            .env_remove("TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME")
            .output()
            .unwrap();
        assert!(result.status.success(), "{:?}", result.stderr);
        assert_eq!(
            String::from_utf8_lossy(&result.stdout).contains("Run tightbeam onboard antigravity"),
            expect_native,
        );
        assert!(!base.exists());
        assert!(!mutation.exists());
    }

    executable(&bin.join("pi"), "#!/bin/sh\nexit 0\n");
    for (endpoint, selected, other) in [
        (None, "opencode-go", "local-openai"),
        (
            Some("http://fixture.invalid"),
            "local-openai",
            "opencode-go",
        ),
    ] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_tightbeam"));
        command
            .args(["setup", "--mode", "quick", "--dry-run"])
            .env("HOME", &temporary)
            .env("PATH", &path)
            .env("SETUP_TEST_MUTATION", &mutation)
            .env("TIGHTBEAM_BASE_DIR", &base)
            .env("TIGHTBEAM_CREDENTIALS_DIRECTORY", &temporary)
            .env_remove("TIGHTBEAM_LOCAL_OPENAI_ENDPOINT");
        if let Some(endpoint) = endpoint {
            command.env("TIGHTBEAM_LOCAL_OPENAI_ENDPOINT", endpoint);
        }
        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(
            stdout.contains(&format!("Set up your {selected} credential")),
            "{stdout}"
        );
        assert!(
            !stdout.contains(&format!("your {other} credential")),
            "{stdout}"
        );
        assert!(!base.exists());
        assert!(!mutation.exists());
    }

    // A finished installation keeps its mode without a question.
    fs::create_dir(&base).unwrap();
    fs::write(
        base.join("setup.json"),
        r#"{"mode":"quick","host":"fixture","port":11373,"main":"fixture","ready":true}"#,
    )
    .unwrap();
    let plans = [vec![], vec!["--mode", "quick"]].map(|mode| {
        let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
            .args(["setup", "--dry-run"])
            .args(mode)
            .env("HOME", &temporary)
            .env("PATH", &path)
            .env("SETUP_TEST_MUTATION", &mutation)
            .env("TIGHTBEAM_BASE_DIR", &base)
            .stdin(Stdio::null())
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    });
    assert!(plans[0].starts_with("- "), "{}", plans[0]);
    assert_eq!(plans[0], plans[1]);
    assert!(!mutation.exists());

    fs::remove_dir_all(temporary).unwrap();
}

#[test]
fn fresh_setup_with_only_dormant_cursor_refuses_before_install_plan() {
    let suffix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let temporary =
        std::env::temp_dir().join(format!("tightbeam-dormant-{}-{suffix}", std::process::id()));
    fs::create_dir(&temporary).unwrap();
    let base = temporary.join("org");
    let bin = temporary.join("bin");
    fs::create_dir(&bin).unwrap();
    let mutation = temporary.join("mutation");

    let inherited = std::env::var_os("PATH").unwrap();
    let node = std::env::split_paths(&inherited)
        .map(|directory| directory.join("node"))
        .find(|path| path.is_file())
        .expect("packaged setup tests require Node");
    std::os::unix::fs::symlink(node, bin.join("node")).unwrap();
    for name in [
        "git",
        "npm",
        "curl",
        "tar",
        "cursor-agent",
        "systemctl",
        "launchctl",
    ] {
        let program = bin.join(name);
        let stub = match name {
            "systemctl" => {
                "#!/bin/sh\ncase \"$2\" in\n  is-active|is-enabled) exit 1;;\n  show-environment) exit 0;;\nesac\nprintf mutation > \"$SETUP_TEST_MUTATION\"\nexit 1\n"
            }
            "launchctl" => {
                "#!/bin/sh\nif [ \"$1\" = print ]; then\n  case \"$2\" in */com.tightbeam.*) exit 1;; esac\n  exit 0\nfi\nprintf mutation > \"$SETUP_TEST_MUTATION\"\nexit 1\n"
            }
            _ => "#!/bin/sh\nexit 0\n",
        };
        fs::write(&program, stub).unwrap();
        fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();
    }

    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["setup", "--mode", "quick", "--dry-run"])
        .env("HOME", &temporary)
        .env("PATH", &bin)
        .env("TIGHTBEAM_BASE_DIR", &base)
        .env("CURSOR_API_KEY", "fixture-cursor-key")
        .env("SETUP_TEST_MUTATION", &mutation)
        .output()
        .unwrap();
    let stderr = String::from_utf8(output.stderr).unwrap();
    assert!(
        !output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stdout)
    );
    assert!(
        stderr.contains("at least one enabled harness CLI"),
        "{stderr}"
    );
    assert!(!String::from_utf8_lossy(&output.stdout).contains("Start a local-only Tightbeam"));
    assert!(!base.exists());
    assert!(!mutation.exists());
    fs::remove_dir_all(temporary).unwrap();
}
