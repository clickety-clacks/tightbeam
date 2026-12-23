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

/// A new satellite gets every selected adapter at the gateway's exact pin, never a
/// bare package name that npm would resolve to the newest release. `ssh` runs its
/// script on this host, and `npm` records the arguments it was given.
#[test]
fn assimilate_installs_every_adapter_at_the_gateways_pin() {
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let root = std::env::temp_dir().join(format!(
        "tightbeam-assimilate-pins-{}-{unique}",
        std::process::id()
    ));
    let bin = root.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let npm_log = root.join("npm-args");
    let program = |name: &str, script: &str| {
        let path = bin.join(name);
        fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    };
    program("ssh", "for script; do :; done\nexec /bin/sh -c \"$script\"");
    program(
        "scp",
        "for to; do from=$last; last=$to; done\nexec cp \"$from\" \"${to#*:}\"",
    );
    program("npm", "printf '%s\\n' \"$@\" > \"$TIGHTBEAM_TEST_NPM_LOG\"");
    for name in ["node", "rsync", "one-cli", "two-cli"] {
        program(name, "exit 0");
    }

    let harness = |name: &str, package: &str| {
        serde_json::json!({
            "id": name, "wire_name": name, "install_package": package,
            "cli_binary": format!("{name}-cli"), "process_markers": [format!("{name}-marker")]
        })
    };
    let live = serde_json::json!([harness("one", "@scope/one-acp"), harness("two", "two-acp")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        read_request(&stream, "GET /harnesses");
        respond(&mut stream, "200 OK", &live.to_string());
        drop(stream);

        let (mut stream, _) = listener.accept().unwrap();
        let body = read_request(&stream, "POST /agent/dispatch");
        assert_eq!(body["verb"], "update-clients");
        let reply = serde_json::json!({"result": {"hosts": [], "adapters": [
            {"package": "two-acp", "version": "2.0.1"},
            {"package": "unselected-acp", "version": "9.9.9"},
            {"package": "@scope/one-acp", "version": "0.119.0"}
        ]}});
        respond(&mut stream, "200 OK", &reply.to_string());
        drop(stream);

        let (mut stream, _) = listener.accept().unwrap();
        let body = read_request(&stream, "POST /agent/dispatch");
        assert_eq!(body["verb"], "register-host");
        respond(&mut stream, "200 OK", r#"{"result":{}}"#);
    });

    let satellite = root.join("satellite");
    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["assimilate", "satellite.invalid", "--base-dir"])
        .arg(&satellite)
        .args(["--as-user", "tester"])
        .current_dir(&root)
        .env("HOME", &root)
        .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
        .env("TIGHTBEAM_BASE_DIR", &root)
        .env("TIGHTBEAM_URL", &url)
        .env("TIGHTBEAM_TOKEN", "fixture-token")
        .env("TIGHTBEAM_TEST_NPM_LOG", &npm_log)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    server.join().unwrap();

    let adapters = fs::canonicalize(&satellite).unwrap().join("adapters");
    let npm_args = fs::read_to_string(&npm_log).unwrap();
    assert_eq!(
        npm_args.lines().collect::<Vec<_>>(),
        [
            "install",
            "--prefix",
            adapters.to_str().unwrap(),
            "--save-exact",
            "@scope/one-acp@0.119.0",
            "two-acp@2.0.1",
        ]
    );
    fs::remove_dir_all(root).unwrap();
}

/// The gateway's begin reply names the vendor sign-in; the CLI runs it from this
/// host's search path, checks the file the adapter expects, and finishes.
#[test]
fn onboarding_runs_the_sign_in_the_gateway_names() {
    check_onboarding_sign_in("cached-codex", None);
}

/// A sign-in program this host does not have is named, and the lease released.
#[test]
fn onboarding_cancels_when_the_named_sign_in_program_is_missing() {
    check_onboarding_sign_in("absent-codex", Some("absent-codex"));
}

fn check_onboarding_sign_in(program: &'static str, expected_error: Option<&str>) {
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

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = std::thread::spawn(move || {
        let (mut begin, _) = listener.accept().unwrap();
        let body = read_request(&begin, "POST /agent/dispatch");
        assert_eq!(body["params"]["phase"], "begin");
        let reply = serde_json::json!({"result": {
            "stagingPath": staging, "leaseId": "fixture-lease", "leaseTtlMs": 10_000,
            "signIn": {
                "method": "program",
                "argv": [program, "login", "--device-auth"],
                "env": {"CODEX_HOME": staging},
                "unset": [],
                "label": "codex device-code login",
                "expect": [staging.join("auth.json")]
            }
        }});
        respond(&mut begin, "200 OK", &reply.to_string());
        drop(begin);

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
        assert!(!output.status.success(), "a missing program reported success");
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
