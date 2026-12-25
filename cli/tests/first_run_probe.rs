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

#[test]
fn probe_reports_receipt_column_type_without_printing_the_receipt() {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "private-first-run-receipt-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir(&base).unwrap();
    {
        let db = rusqlite::Connection::open(base.join("state.db")).unwrap();
        db.execute_batch(
            "CREATE TABLE org_settings (key TEXT PRIMARY KEY, value TEXT);
             CREATE TABLE sessions (sessionKey TEXT, ownerUserId, state TEXT);
             INSERT INTO org_settings VALUES ('first-run-tour', 'fixture-tour');",
        )
        .unwrap();
        db.execute(
            "INSERT INTO sessions VALUES ('fixture-tour', ?1, 'active')",
            [b"private-owner-marker".as_slice()],
        )
        .unwrap();
    }
    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["onboard", "--first-run", "--check"])
        .env("TIGHTBEAM_BASE_DIR", &base)
        .output()
        .unwrap();
    fs::remove_dir_all(base).unwrap();

    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    let warning = String::from_utf8(output.stderr).unwrap();
    assert!(
        warning
            .contains("could not decode bootstrap receipt: InvalidColumnType at column 1 (Blob)")
    );
    assert!(!warning.contains("private-"));
}

#[cfg(unix)]
#[test]
fn probe_reports_malformed_base_dir_and_uses_the_same_fallback() {
    use std::ffi::OsString;
    use std::os::unix::ffi::OsStringExt;

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let fallback = std::env::temp_dir().join(format!(
        "tightbeam-first-run-fallback-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir(&fallback).unwrap();
    fs::write(fallback.join("first-run-onboarding.done"), b"").unwrap();
    let private_value = OsString::from_vec(b"private-value-\xff".to_vec());
    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["onboard", "--first-run", "--check"])
        .env("TIGHTBEAM_BASE_DIR", &private_value)
        .env("TIGHTBEAM_HOME", &fallback)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert!(output.stdout.is_empty());
    let warning = String::from_utf8(output.stderr).unwrap();
    assert!(warning.contains("could not read TIGHTBEAM_BASE_DIR (NotUnicode)"));
    assert!(!warning.contains("private-value"));

    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["onboard", "--first-run", "--check"])
        .env("TIGHTBEAM_BASE_DIR", &fallback)
        .env("TIGHTBEAM_HOME", &private_value)
        .output()
        .unwrap();
    fs::remove_dir_all(fallback).unwrap();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert!(output.stdout.is_empty() && output.stderr.is_empty());
}

#[cfg(unix)]
#[test]
fn onboarding_logs_safe_config_causes_and_keeps_the_existing_guidance() {
    use std::ffi::OsString;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;
    use std::os::unix::ffi::OsStringExt;
    use std::time::Duration;

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "tightbeam-onboarding-config-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir(&base).unwrap();
    {
        let db = rusqlite::Connection::open(base.join("state.db")).unwrap();
        db.execute_batch(
            "CREATE TABLE org_settings (key TEXT, value TEXT);
             CREATE TABLE sessions (sessionKey TEXT, ownerUserId TEXT, state TEXT);
             INSERT INTO org_settings VALUES ('first-run-tour', 'fixture-tour');
             INSERT INTO sessions VALUES ('fixture-tour', 'fixture-owner', 'active');",
        )
        .unwrap();
    }
    fs::write(base.join("gateway.json"), r#"{"port":19214}"#).unwrap();

    let valid_chat = r#"{"gateway":"http://127.0.0.1:19214","principalKey":"fixture-owner"}"#;
    let malformed_origins = serde_json::json!({"version": 1, "gateways": [
        {"origin": "private/relative-origin", "baseDir": &base},
        {"origin": "http://127.0.0.1:19214", "baseDir": &base, "aliases": ["https://private-alias@invalid.example"]}
    ]}).to_string();
    enum MapFixture<'a> {
        File(&'a str),
        Directory,
    }

    let directory_error = format!(
        "could not decode Chat Gateway map (Io/{:?})",
        std::io::Error::from_raw_os_error(libc::EISDIR).kind()
    );
    let cases = [
        (
            "503 Unavailable",
            "private-config-payload",
            None,
            vec!["Chat configuration HTTP status 503"],
            "could not read Chat's configuration. Start Chat and rerun setup.",
        ),
        (
            "200 OK",
            "!private-config-payload",
            None,
            vec!["could not decode Chat configuration (Syntax)"],
            "Chat returned invalid configuration",
        ),
        (
            "200 OK",
            valid_chat,
            Some(MapFixture::File("!private-map-payload")),
            vec!["could not decode Chat Gateway map (Syntax)"],
            "Chat Gateway map contains invalid JSON",
        ),
        (
            "200 OK",
            valid_chat,
            Some(MapFixture::File(malformed_origins.as_str())),
            vec![
                "invalid Chat Gateway map origin (Parse/RelativeUrlWithoutBase)",
                "invalid Chat Gateway map alias (RejectedByPolicy)",
            ],
            "Chat's configured Gateway does not map to this installation",
        ),
        (
            "200 OK",
            valid_chat,
            Some(MapFixture::Directory),
            vec![directory_error.as_str()],
            "Chat Gateway map contains invalid JSON",
        ),
    ];

    for (status, body, map, diagnostics, refusal) in cases {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let chat = format!("http://{}", listener.local_addr().unwrap());
        let response = format!(
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            for line in BufReader::new(&stream).lines() {
                if line.unwrap().is_empty() {
                    break;
                }
            }
            stream.write_all(response.as_bytes()).unwrap();
        });

        let mut command = Command::new(env!("CARGO_BIN_EXE_tightbeam"));
        command
            .args(["onboard", "--first-run"])
            .env("TIGHTBEAM_BASE_DIR", &base)
            .env(
                "TIGHTBEAM_CHAT_URL",
                OsString::from_vec(b"private-url-\xff".to_vec()),
            )
            .env("CHAT_PUBLIC_ORIGIN", &chat)
            .env_remove("CHAT_GATEWAY_MAP_FILE");
        match map {
            Some(MapFixture::File(contents)) => {
                let path = base.join("chat-map.json");
                fs::write(&path, contents).unwrap();
                command.env("CHAT_GATEWAY_MAP_FILE", path);
            }
            Some(MapFixture::Directory) => {
                let path = base.join("private-map-directory");
                fs::create_dir(&path).unwrap();
                command.env("CHAT_GATEWAY_MAP_FILE", path);
            }
            None => {}
        }
        let output = command.output().unwrap();
        assert_eq!(output.status.code(), Some(1), "{output:?}");
        assert!(output.stdout.is_empty());
        let stderr = String::from_utf8(output.stderr).unwrap();
        assert!(stderr.contains("could not read TIGHTBEAM_CHAT_URL (NotUnicode)"));
        for diagnostic in diagnostics {
            assert!(stderr.contains(diagnostic), "{stderr}");
        }
        assert_eq!(
            stderr.lines().last().unwrap(),
            format!("First-run onboarding: {refusal}")
        );
        assert!(!stderr.contains("private-"), "{stderr}");
        assert!(!stderr.contains(&chat), "{stderr}");
        server.join().unwrap();
    }

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let chat = format!("http://{}", listener.local_addr().unwrap());
    drop(listener);
    let output = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["onboard", "--first-run"])
        .env("TIGHTBEAM_BASE_DIR", &base)
        .env("TIGHTBEAM_CHAT_URL", &chat)
        .env_remove("CHAT_GATEWAY_MAP_FILE")
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    let stderr = String::from_utf8(output.stderr).unwrap();
    assert!(
        stderr.contains("Chat configuration transport failed (ConnectionFailed/ConnectionRefused)")
    );
    assert_eq!(
        stderr.lines().last().unwrap(),
        "First-run onboarding: could not read Chat's configuration. Start Chat and rerun setup."
    );
    assert!(!stderr.contains(&chat));

    assert!(!base.join("first-run-onboarding.opened").exists());
    fs::remove_dir_all(base).unwrap();
}

#[cfg(unix)]
#[test]
fn onboarding_keeps_the_chat_link_when_the_browser_launcher_is_missing() {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::time::Duration;

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "tightbeam-onboarding-browser-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir(&base).unwrap();
    rusqlite::Connection::open(base.join("state.db"))
        .unwrap()
        .execute_batch(
            "CREATE TABLE org_settings (key TEXT, value TEXT);
             CREATE TABLE sessions (sessionKey TEXT, ownerUserId TEXT, state TEXT);
             INSERT INTO org_settings VALUES ('first-run-tour', 'fixture-tour');
             INSERT INTO sessions VALUES ('fixture-tour', 'fixture-owner', 'active');",
        )
        .unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    fs::write(
        base.join("gateway.json"),
        serde_json::json!({"url": url}).to_string(),
    )
    .unwrap();
    let chat_config = serde_json::json!({"gateway": url, "principalKey": "fixture-owner"});
    let server = std::thread::spawn(move || {
        for (path, body) in [
            ("GET /chat-config.json ", chat_config.to_string()),
            ("POST /agent/dispatch ", r#"{"result":{}}"#.to_owned()),
        ] {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut request = BufReader::new(&stream);
            let mut line = String::new();
            request.read_line(&mut line).unwrap();
            assert!(line.starts_with(path), "{line}");
            let mut length = 0;
            loop {
                line.clear();
                request.read_line(&mut line).unwrap();
                if line.trim().is_empty() {
                    break;
                }
                if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                    length = value.trim().parse().unwrap();
                }
            }
            request.read_exact(&mut vec![0; length]).unwrap();
            write!(
                stream,
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            )
            .unwrap();
        }
    });

    // Setup opens a browser only when a person is at a terminal, so the
    // installer runs on a pseudo-terminal here.
    let (mut master, slave) = {
        use std::os::fd::FromRawFd;
        let (mut master, mut slave) = (0, 0);
        let opened = unsafe {
            libc::openpty(
                &mut master,
                &mut slave,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        assert_eq!(opened, 0, "{}", std::io::Error::last_os_error());
        unsafe { (fs::File::from_raw_fd(master), fs::File::from_raw_fd(slave)) }
    };
    let child = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["onboard", "--first-run"])
        .env("TIGHTBEAM_BASE_DIR", &base)
        .env("TIGHTBEAM_CHAT_URL", &url)
        .env("DISPLAY", ":0")
        .env("PATH", &base)
        .env_remove("SSH_CONNECTION")
        .env_remove("CHAT_GATEWAY_MAP_FILE")
        .stdin(slave.try_clone().unwrap())
        .stdout(slave)
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let reader = std::thread::spawn(move || {
        let mut stdout = Vec::new();
        // The read ends with EIO once the installer closes the terminal.
        let _ = master.read_to_end(&mut stdout);
        stdout
    });
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let stdout = String::from_utf8(reader.join().unwrap()).unwrap();
    assert!(
        stdout.starts_with("Open Tightbeam Chat (Tour Guide): "),
        "{stdout}"
    );
    assert!(stdout.contains("/tuner?session=fixture-tour"), "{stdout}");
    let stderr = String::from_utf8(output.stderr).unwrap();
    assert!(stderr.contains("could not start browser launcher (NotFound)"));
    assert!(
        stderr.ends_with("First-run onboarding: the Gateway did not confirm the onboarding wake\n")
    );
    assert!(!stderr.contains(&url) && !stderr.contains("fixture-tour"));
    assert!(base.join("first-run-onboarding.opened").exists());
    assert!(!base.join("first-run-onboarding.done").exists());
    server.join().unwrap();
    fs::remove_dir_all(base).unwrap();
}
