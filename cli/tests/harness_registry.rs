#![cfg(unix)]

use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[test]
fn assimilation_requires_live_satellite_capability_before_ssh() {
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let root = std::env::temp_dir().join(format!(
        "tightbeam-registry-cli-{}-{unique}",
        std::process::id()
    ));
    fs::create_dir(&root).unwrap();
    let cached = serde_json::json!([{
        "id": "third",
        "wire_name": "Third-Adapter",
        "install_package": "fixture-package",
        "cli_binary": "fixture-cli",
        "process_markers": ["fixture-marker"],
        "providers": [{"id": "Third.Provider/1"}]
    }]);
    fs::write(root.join("harnesses.json"), cached.to_string()).unwrap();
    let ssh = root.join("ssh");
    fs::write(
        &ssh,
        "#!/bin/sh\nprintf 'unexpected ssh command' >&2\nexit 1\n",
    )
    .unwrap();
    fs::set_permissions(&ssh, fs::Permissions::from_mode(0o755)).unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let mut live = cached;
    live[0]["satellite"] = serde_json::json!(false);
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut reader = BufReader::new(&stream);
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        assert!(line.starts_with("GET /harnesses "));
        let mut authenticated = false;
        loop {
            line.clear();
            reader.read_line(&mut line).unwrap();
            if line.trim().is_empty() {
                break;
            }
            authenticated |= line.eq_ignore_ascii_case("authorization: Bearer fixture-token\r\n");
        }
        assert!(authenticated);
        let body = live.to_string();
        write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
    });
    let command = || {
        let mut cli = Command::new(env!("CARGO_BIN_EXE_tightbeam"));
        cli.current_dir(&root)
            .env("TIGHTBEAM_BASE_DIR", &root)
            .env("TIGHTBEAM_URL", &url)
            .env("TIGHTBEAM_TOKEN", "fixture-token")
            .env("PATH", &root);
        cli
    };
    let arguments = [
        "assimilate",
        "fixture.invalid",
        "--harness",
        "Third-Adapter",
        "--as-user",
        "tester",
    ];
    let result = command().args(arguments).output().unwrap();
    assert!(!result.status.success());
    let stderr = String::from_utf8(result.stderr).unwrap();
    assert!(
        stderr.contains("harness is local-only and cannot be assimilated: Third-Adapter"),
        "{stderr}"
    );
    server.join().unwrap();

    let result = command().args(arguments).output().unwrap();
    assert!(!result.status.success());
    let stderr = String::from_utf8(result.stderr).unwrap();
    assert!(stderr.contains("harness checks unavailable"), "{stderr}");
    assert!(!stderr.contains("unexpected ssh command"), "{stderr}");

    let help = command().args(["help", "onboard"]).output().unwrap();
    assert!(help.status.success());
    assert!(
        String::from_utf8(help.stdout)
            .unwrap()
            .contains("Third.Provider/1")
    );
    let unsupported = command()
        .args(["onboard", "Third.Provider/1", "--api-key"])
        .output()
        .unwrap();
    assert!(!unsupported.status.success());
    assert!(
        String::from_utf8(unsupported.stderr)
            .unwrap()
            .contains("no supported onboarding ceremony for Third.Provider/1")
    );
    fs::remove_dir_all(root).unwrap();
}
