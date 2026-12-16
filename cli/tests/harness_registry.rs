#![cfg(unix)]

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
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

#[test]
fn onboarding_cancels_after_an_answered_catalog_refusal() {
    check_onboarding_catalog(
        Some("403 Forbidden"),
        r#"{"error":{"code":"forbidden","message":"fixture refusal"}}"#,
        Some("fixture refusal"),
    );
}

#[test]
fn onboarding_cancels_when_live_descriptors_are_malformed() {
    check_onboarding_catalog(
        Some("200 OK"),
        r#"[{"id":"codex","wire_name":"codex","cli_binary":"codex","install_package":"pkg","process_markers":[],"providers":false}]"#,
        Some("harness providers must be an array"),
    );
}

#[test]
fn onboarding_uses_cached_executable_on_transport_loss_after_begin() {
    check_onboarding_catalog(None, "", None);
}

fn check_onboarding_catalog(
    catalog_status: Option<&'static str>,
    catalog_body: &'static str,
    expected_error: Option<&str>,
) {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let root = std::env::temp_dir().join(format!(
        "tightbeam-onboard-registry-{}-{unique}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir(&root).unwrap();
    let staging = root.join("staging");
    fs::create_dir(&staging).unwrap();
    let marker = root.join("vendor-started");
    let cached_binary = root.join("cached-codex");
    fs::write(&cached_binary, "#!/bin/sh\nprintf started > \"$TIGHTBEAM_TEST_VENDOR_MARKER\"\nprintf '{}' > \"$CODEX_HOME/auth.json\"\n").unwrap();
    fs::set_permissions(&cached_binary, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(
        root.join("harnesses.json"),
        serde_json::json!([{
            "id": "codex", "wire_name": "codex", "cli_binary": "cached-codex",
            "install_package": "pkg", "process_markers": []
        }])
        .to_string(),
    )
    .unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = std::thread::spawn(move || {
        let (mut begin, _) = listener.accept().unwrap();
        let body = read_request(&begin, "POST /agent/dispatch");
        assert_eq!(body["params"]["phase"], "begin");
        let reply = serde_json::json!({"result": {
            "stagingPath": staging, "leaseId": "fixture-lease", "leaseTtlMs": 10_000
        }});
        respond(&mut begin, "200 OK", &reply.to_string());
        drop(begin);

        let (mut catalog, _) = listener.accept().unwrap();
        read_request(&catalog, "GET /harnesses");
        if let Some(status) = catalog_status {
            respond(&mut catalog, status, catalog_body);
        }
        drop(catalog);

        let (mut terminal, _) = listener.accept().unwrap();
        let body = read_request(&terminal, "POST /agent/dispatch");
        assert_eq!(body["params"]["leaseId"], "fixture-lease");
        respond(
            &mut terminal,
            "200 OK",
            r#"{"result":{"status":"onboarded"}}"#,
        );
        body["params"]["phase"].as_str().unwrap().to_owned()
    });

    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["onboard", "openai", "--as-user", "tester"])
        .current_dir(&root)
        .env("HOME", &root)
        .env("PATH", &root)
        .env("TIGHTBEAM_BASE_DIR", &root)
        .env("TIGHTBEAM_URL", &url)
        .env("TIGHTBEAM_TOKEN", "fixture-token")
        .env("TIGHTBEAM_MACHINE", "fixture-host")
        .env("TIGHTBEAM_TEST_VENDOR_MARKER", &marker)
        .output()
        .unwrap();
    let terminal = server.join().unwrap();
    let stderr = String::from_utf8(output.stderr).unwrap();
    if let Some(error) = expected_error {
        assert!(
            !output.status.success(),
            "answered {catalog_status:?} started the vendor"
        );
        assert!(stderr.contains(error), "{stderr}");
        assert_eq!(terminal, "cancel");
        assert!(!marker.exists());
    } else {
        assert!(output.status.success(), "{stderr}");
        assert_eq!(terminal, "finish");
        assert!(marker.exists());
    }
    fs::remove_dir_all(root).unwrap();
}

fn read_request(stream: &TcpStream, path: &str) -> serde_json::Value {
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    assert!(line.starts_with(&format!("{path} ")), "{line}");
    let mut length = 0;
    loop {
        line.clear();
        reader.read_line(&mut line).unwrap();
        if line.trim().is_empty() {
            break;
        }
        if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = value.trim().parse().unwrap();
        }
    }
    if length == 0 {
        return serde_json::Value::Null;
    }
    let mut bytes = vec![0; length];
    reader.read_exact(&mut bytes).unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

fn respond(stream: &mut TcpStream, status: &str, body: &str) {
    write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .unwrap();
}
