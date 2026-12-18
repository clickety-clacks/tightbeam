use std::io::{Read, Write};
use std::net::TcpListener;
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

struct Root(std::path::PathBuf);

impl Root {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = std::env::temp_dir().join(format!(
            "tightbeam-dispatch-error-causes-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir(&path).unwrap();
        Self(path)
    }

    fn cli(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_tightbeam"));
        command
            .env_clear()
            .env("TIGHTBEAM_BASE_DIR", &self.0)
            // Bounds the .tightbeam-session walk to this test's own directory.
            .env("TIGHTBEAM_SESSION_DISCOVERY_ROOT", self.0.canonicalize().unwrap())
            .current_dir(&self.0);
        command
    }
}

impl Drop for Root {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn stderr(output: &Output) -> &str {
    std::str::from_utf8(&output.stderr).unwrap()
}

/// Answers one request with a 200 whose body is not JSON.
fn malformed_gateway() -> (String, std::thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let worker = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut received = Vec::new();
        let mut chunk = [0; 4096];
        loop {
            let count = stream.read(&mut chunk).unwrap();
            received.extend_from_slice(&chunk[..count]);
            let text = String::from_utf8_lossy(&received);
            if let Some(end) = text.find("\r\n\r\n") {
                let length = text[..end]
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().unwrap())
                    })
                    .unwrap_or(0);
                if received.len() >= end + 4 + length {
                    break;
                }
            }
            assert!(count > 0, "request ended early");
        }
        let body = "{not json";
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
    });
    (url, worker)
}

#[test]
fn session_diagnose_names_the_decoder_class_of_a_malformed_reply() {
    let root = Root::new();
    let (url, worker) = malformed_gateway();
    let output = root
        .cli()
        .args(["session-diagnose", "--session", "seat", "--as-user", "fixture"])
        .env("TIGHTBEAM_URL", url)
        .env("TIGHTBEAM_TOKEN", "synthetic-loopback-token")
        .output()
        .unwrap();
    worker.join().unwrap();
    assert!(!output.status.success(), "{output:?}");
    let stderr = stderr(&output);
    assert!(
        stderr.contains(
            "tightbeam: diagnostic response is not valid JSON (Syntax at line 1, column 2)"
        ),
        "{stderr}"
    );
    assert!(stderr.contains("diagnostic_response_invalid"), "{stderr}");
    assert!(!stderr.contains("not json"), "reply bytes stay private: {stderr}");
}

#[cfg(unix)]
#[test]
fn a_non_unicode_gateway_setting_is_named_when_it_is_ignored() {
    use std::os::unix::ffi::OsStrExt;
    let root = Root::new();
    let output = root
        .cli()
        .args(["list", "--as-user", "fixture"])
        .env(
            "TIGHTBEAM_URL",
            std::ffi::OsStr::from_bytes(b"http://127.0.0.1:1/\xff"),
        )
        .env("TIGHTBEAM_TOKEN", "synthetic-loopback-token")
        .output()
        .unwrap();
    assert!(!output.status.success(), "{output:?}");
    let stderr = stderr(&output);
    assert!(
        stderr.contains("tightbeam: TIGHTBEAM_URL is not valid Unicode; ignoring it"),
        "{stderr}"
    );
    assert!(
        stderr.contains("explicit gateway settings require both TIGHTBEAM_URL and TIGHTBEAM_TOKEN"),
        "{stderr}"
    );
}

#[cfg(unix)]
#[test]
fn non_unicode_identity_and_base_dir_settings_are_named_when_ignored() {
    use std::os::unix::ffi::OsStrExt;
    let root = Root::new();
    let output = root
        .cli()
        .args(["list", "--as-user", "fixture"])
        .env("HOME", &root.0)
        .env("TIGHTBEAM_URL", "http://127.0.0.1:1")
        .env("TIGHTBEAM_TOKEN", "synthetic-loopback-token")
        .env(
            "TIGHTBEAM_AS_PROCESS",
            std::ffi::OsStr::from_bytes(b"sentinel-\xff"),
        )
        .env(
            "TIGHTBEAM_BASE_DIR",
            std::ffi::OsStr::from_bytes(b"/nonexistent-\xff"),
        )
        .output()
        .unwrap();
    let stderr = stderr(&output);
    assert!(
        stderr.contains("tightbeam: TIGHTBEAM_AS_PROCESS is not valid Unicode; ignoring it"),
        "{stderr}"
    );
    assert!(
        stderr.contains("tightbeam: TIGHTBEAM_BASE_DIR is not valid Unicode; ignoring it"),
        "{stderr}"
    );
}
