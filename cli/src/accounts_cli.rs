use crate::args::{AccountAction, Identity};
use crate::dispatch::{self, Endpoint};
use crate::session_connect::{ReadSelection, encode_path, is_org_credential};
use serde_json::Value;
use std::fmt::Write as _;
use std::io::{self, Write};
use std::time::Duration;

#[derive(Debug, PartialEq, Eq)]
enum ReadError {
    Transport,
    InvalidJson,
    Http { status: u16, body: Value },
}

fn read_json(
    endpoint: &Endpoint,
    selection: &ReadSelection,
    path: &str,
) -> Result<Value, ReadError> {
    let path = selection.request_path(path);
    let request = dispatch::gateway_request("GET", endpoint, &path, Some(Duration::from_secs(15)));
    let response = match request.call() {
        Ok(response) | Err(ureq::Error::Status(_, response)) => response,
        Err(ureq::Error::Transport(error)) => {
            eprintln!("Account request transport failed ({:?})", error.kind());
            return Err(ReadError::Transport);
        }
    };
    let status = response.status();
    let body = response.into_string().map_err(|error| {
        eprintln!("Account response read failed ({:?})", error.kind());
        ReadError::Transport
    })?;
    let parsed = serde_json::from_str::<Value>(&body);
    if !(200..300).contains(&status) {
        return Err(ReadError::Http {
            status,
            body: parsed.unwrap_or(Value::Null),
        });
    }
    parsed.map_err(|error| {
        eprintln!("Account response decode failed ({:?})", error.classify());
        ReadError::InvalidJson
    })
}

impl std::fmt::Display for ReadError {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Transport => output.write_str("gateway connection lost while reading"),
            Self::InvalidJson => output.write_str("gateway response was not valid JSON"),
            Self::Http { status, body } => {
                write!(output, "gateway HTTP {status}")?;
                if let Some(code) = body.pointer("/error/code").and_then(Value::as_str) {
                    write!(output, " {code}")?;
                }
                if let Some(message) = body.pointer("/error/message").and_then(Value::as_str) {
                    write!(output, ": {message}")?;
                }
                Ok(())
            }
        }
    }
}

fn read_selection(endpoint: &Endpoint, identity: &Identity) -> Result<ReadSelection, String> {
    if matches!(identity, Identity::User(_)) && !is_org_credential(endpoint) {
        return Err(
            "--as-user for account reads requires an organization credential".into(),
        );
    }
    Ok(ReadSelection::for_invocation(endpoint, identity))
}

pub(crate) fn run_accounts(
    endpoint: &Endpoint,
    identity: &Identity,
    action: &AccountAction,
    json: bool,
) -> Result<(), String> {
    let path = match action {
        AccountAction::List => "/api/accounts".into(),
        AccountAction::Show(account) => format!("/api/accounts/{}", encode_path(account)),
        _ => return Err("account mutations use dispatch".into()),
    };
    let selection = read_selection(endpoint, identity)?;
    let body = read_json(endpoint, &selection, &path).map_err(|error| error.to_string())?;
    let output = if json {
        format!("{body}\n")
    } else if matches!(action, AccountAction::List) {
        let accounts = body["accounts"]
            .as_array()
            .ok_or_else(|| "gateway account list did not include accounts".to_owned())?;
        if accounts.is_empty() {
            "No provider accounts.\n".into()
        } else {
            accounts.iter().map(account_summary).collect()
        }
    } else {
        account_summary(&body)
    };
    emit(&output)
}

fn emit(text: &str) -> Result<(), String> {
    let mut output = io::stdout().lock();
    output
        .write_all(text.as_bytes())
        .and_then(|()| output.flush())
        .map_err(|error| error.to_string())
}

fn scalar(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Number(number) => number.to_string(),
        Value::Bool(boolean) => boolean.to_string(),
        _ => "unknown".into(),
    }
}

fn with_reason(value: &Value, reason: &Value) -> String {
    match reason.as_str() {
        Some(reason) if !reason.is_empty() => format!("{} ({reason})", scalar(value)),
        _ => scalar(value),
    }
}

fn account_summary(account: &Value) -> String {
    let mut output = format!(
        "{} ({}) · {} on {}",
        scalar(&account["label"]),
        scalar(&account["id"]),
        scalar(&account["harness"]),
        scalar(&account["host"]),
    );
    if account["serving"] == true {
        output.push_str(" [serving]");
    }
    let _ = writeln!(
        output,
        "\n  Login: {}  Enabled: {}",
        with_reason(&account["loginState"], &account["loginReason"]),
        scalar(&account["enabled"]),
    );
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn account_read_uses_get_with_org_bearer_and_selected_user() {
        use std::io::{BufRead, BufReader};
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = Endpoint {
            base: format!("http://{}", listener.local_addr().unwrap()),
            token: "tbc_fixture".into(),
            origin: dispatch::Origin::Named,
        };
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let mut headers = String::new();
            let mut reader = BufReader::new(&mut stream);
            loop {
                let mut line = String::new();
                assert_ne!(reader.read_line(&mut line).unwrap(), 0);
                if line == "\r\n" {
                    break;
                }
                headers.push_str(&line);
            }
            assert!(headers.starts_with("GET /api/accounts?asUser=fixture%20admin HTTP/1.1"));
            assert!(headers.to_ascii_lowercase().contains("authorization: bearer tbc_fixture"));
            let body = r#"{"accounts":[]}"#;
            write!(
                stream,
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            )
            .unwrap();
        });

        let selection = read_selection(&endpoint, &Identity::User("fixture admin".into())).unwrap();
        assert_eq!(
            read_json(&endpoint, &selection, "/api/accounts").unwrap(),
            serde_json::json!({"accounts": []})
        );
        server.join().unwrap();
    }

    #[test]
    fn account_summary_keeps_login_status_and_serving_separate() {
        let account = serde_json::json!({
            "id": "acct_backup",
            "host": "worker.example",
            "provider": "anthropic",
            "harness": "claude",
            "label": "Backup login",
            "loginState": "needs_sign_in",
            "loginReason": "file_missing",
            "enabled": true,
            "serving": false,
        });
        let text = account_summary(&account);
        assert_eq!(
            text,
            "Backup login (acct_backup) · claude on worker.example\n  Login: needs_sign_in (file_missing)  Enabled: true\n",
        );
        let mut serving = account;
        serving["serving"] = Value::Bool(true);
        assert!(account_summary(&serving).contains("[serving]"));
    }

}
