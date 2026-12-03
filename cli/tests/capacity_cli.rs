use serde_json::{Value, json};
use std::io::{self, BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::time::Duration;
use tungstenite::{Message, WebSocket};

// Subset of the gateway fixture captured from the capacity route implementation.
// Source: test/support/fixtures/capacity/wire.json at c16bc3ee.
const WIRE: &str = include_str!("fixtures/capacity_wire_931.json");

fn fixture_socket(listener: &TcpListener) -> TcpStream {
    let (socket, _) = listener.accept().unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    socket
}

fn serve_snapshot(socket: TcpStream, body: &Value, before_reply: impl FnOnce()) {
    serve_read(
        socket,
        "/api/capacity?refresh=cache&asUser=operator",
        body,
        before_reply,
    );
}

fn serve_read(socket: TcpStream, path: &str, body: &Value, before_reply: impl FnOnce()) {
    serve_http(socket, path, "200 OK", body, before_reply);
}

fn serve_http(
    mut socket: TcpStream,
    path: &str,
    status: &str,
    body: &Value,
    before_reply: impl FnOnce(),
) {
    let request: Vec<_> = BufReader::new(&socket)
        .lines()
        .map(Result::unwrap)
        .take_while(|line| !line.is_empty())
        .collect();
    assert_eq!(request[0], format!("GET {path} HTTP/1.1"));
    assert!(
        request
            .iter()
            .any(|header| { header.eq_ignore_ascii_case("authorization: Bearer tbc_synthetic") })
    );
    before_reply();
    let body = body.to_string();
    write!(
        socket,
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len(),
    )
    .unwrap();
}

fn send_frame(socket: &mut WebSocket<TcpStream>, frame: Value) {
    socket.send(Message::Text(frame.to_string())).unwrap();
}

fn receive_frame(socket: &mut WebSocket<TcpStream>) -> Value {
    serde_json::from_str(socket.read().unwrap().to_text().unwrap()).unwrap()
}

fn serve_subscription(listener: &TcpListener, account: Option<&str>) -> WebSocket<TcpStream> {
    let mut socket = tungstenite::accept(fixture_socket(listener)).unwrap();
    assert_eq!(
        receive_frame(&mut socket),
        json!({"type":"auth", "token":"tbc_synthetic", "asUser":"operator"}),
    );
    send_frame(
        &mut socket,
        json!({"type":"auth_result", "success":true, "isAdmin":true}),
    );
    let mut subscribe = json!({"type":"subscribe", "protocolVersion":2, "subscriptionId":"capacity-watch",
    "filters":{"classes":[
        "capacity.changed","provider_account.changed","provider_account.removed",
        "account_serving.changed","account_limit.changed"
    ]}});
    if let Some(account) = account {
        subscribe["filters"]["accountId"] = json!(account);
    }
    assert_eq!(receive_frame(&mut socket), subscribe);
    // Without readiness the client must not start REST.
    listener.set_nonblocking(true).unwrap();
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        io::ErrorKind::WouldBlock
    );
    listener.set_nonblocking(false).unwrap();
    send_frame(
        &mut socket,
        json!({"type":"subscription_ready", "subscriptionId":"capacity-watch"}),
    );
    socket
}

#[test]
fn capacity_watch_reconciles_during_snapshot_and_rebuilds_after_reload() {
    let wire: Value = serde_json::from_str(WIRE).unwrap();
    let baseline = wire["usageCache"]["body"].clone();
    let mut event = wire["capacityChanged"].clone();
    event["type"] = json!("change");
    event["schemaVersion"] = json!(2);
    event["subscriptionId"] = json!("capacity-watch");
    event["seq"] = json!(1);
    let mut updated = baseline.clone();
    updated["results"][0]["sample"]["windows"][0]["usedPercent"] = json!(77);
    let rebuilt = json!({
        "generatedAt": 1795570014000_i64, "results": [],
        "counts": {"live":0, "cache":0, "stale":0, "error":0},
    });
    let expected = [baseline.clone(), updated.clone(), rebuilt.clone()];
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());

    let server = std::thread::spawn(move || {
        let mut socket = serve_subscription(&listener, None);
        serve_snapshot(fixture_socket(&listener), &baseline, || {
            send_frame(&mut socket, event)
        });
        serve_snapshot(fixture_socket(&listener), &updated, || {});
        send_frame(
            &mut socket,
            json!({"type":"reload_required", "reason":"backlog_overflow"}),
        );
        drop(socket);
        let _socket = serve_subscription(&listener, None);
        serve_snapshot(fixture_socket(&listener), &rebuilt, || {});
    });
    let mut child = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
        .args(["capacity", "watch", "--json", "--as-user", "operator"])
        .current_dir(std::env::temp_dir())
        .env("TIGHTBEAM_URL", url)
        .env("TIGHTBEAM_TOKEN", "tbc_synthetic")
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let (send, receive) = std::sync::mpsc::channel();
    let reader = std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            if send.send(line).is_err() {
                break;
            }
        }
    });

    let snapshots = (0..expected.len())
        .map(|_| receive.recv_timeout(Duration::from_secs(8)))
        .collect::<Result<Vec<_>, _>>();
    let _ = child.kill();
    child.wait().unwrap();
    reader.join().unwrap();

    for (line, snapshot) in snapshots.unwrap().into_iter().zip(expected) {
        assert_eq!(
            serde_json::from_str::<Value>(&line.unwrap()).unwrap(),
            snapshot
        );
    }
    server.join().unwrap();
}

#[test]
fn flag_off_exits_with_the_gateway_message_including_watch() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = std::thread::spawn(move || {
        let disabled = json!({"resource":"capacity","schemaVersion":1,
            "error":{"code":"CAPACITY_DISABLED","message":"Capacity is disabled on this gateway."}});
        for path in [
            "/api/capacity?asUser=operator",
            "/api/capacity/acct_example?asUser=operator",
        ] {
            serve_http(
                fixture_socket(&listener),
                path,
                "503 Service Unavailable",
                &disabled,
                || {},
            );
        }
        for (account, path) in [
            (None, "/api/capacity?refresh=cache&asUser=operator"),
            (
                Some("acct_example"),
                "/api/capacity/acct_example?refresh=cache&asUser=operator",
            ),
        ] {
            let _socket = serve_subscription(&listener, account);
            serve_http(
                fixture_socket(&listener),
                path,
                "503 Service Unavailable",
                &disabled,
                || {},
            );
        }
    });

    let disabled = "gateway HTTP 503 CAPACITY_DISABLED: Capacity is disabled on this gateway.";
    for (args, expected) in [
        (&["capacity", "show"][..], disabled),
        (&["capacity", "show", "--account", "acct_example"], disabled),
        (&["capacity", "watch"], disabled),
        (
            &["capacity", "watch", "--account", "acct_example"],
            disabled,
        ),
    ] {
        let mut child = Command::new(env!("CARGO_BIN_EXE_tightbeam"))
            .args(args)
            .args(["--json", "--as-user", "operator"])
            .current_dir(std::env::temp_dir())
            .env("TIGHTBEAM_URL", &url)
            .env("TIGHTBEAM_TOKEN", "tbc_synthetic")
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while child.try_wait().unwrap().is_none() {
            if std::time::Instant::now() >= deadline {
                child.kill().unwrap();
                child.wait().unwrap();
                panic!("{args:?} did not exit on an unavailable endpoint");
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let output = child.wait_with_output().unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(output.stdout.is_empty());
        let stderr = String::from_utf8(output.stderr).unwrap();
        assert!(stderr.contains(expected), "{stderr}");
    }
    server.join().unwrap();
}
