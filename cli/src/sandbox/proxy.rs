//! The way to the gateway from inside an archetype sandbox.
//!
//! A sandbox has no direct route, only sandbox-runtime's allowlist proxy, which
//! `HTTP_PROXY` names. The runtime also lists loopback in `NO_PROXY`, for servers
//! an agent starts itself. The gateway is on the host's loopback, so the CLI
//! takes the proxy for it whatever `NO_PROXY` says.

use std::io::{self, Read, Write};
use std::net::TcpStream;

use base64::{Engine as _, prelude::BASE64_STANDARD};
use tungstenite::handshake::client::Response;
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Error, WebSocket};
use url::Url;

struct Proxy {
    host: String,
    port: u16,
    user: String,
    password: String,
}

fn sandbox_proxy() -> Option<Proxy> {
    if std::env::var("SANDBOX_RUNTIME").ok()? != "1" {
        return None;
    }
    let url = Url::parse(&std::env::var("HTTP_PROXY").ok()?).ok()?;
    Some(Proxy {
        host: url.host_str()?.to_owned(),
        port: url.port_or_known_default()?,
        user: decode(url.username()),
        password: decode(url.password().unwrap_or("")),
    })
}

/// Percent-decode a URL's user information.
fn decode(value: &str) -> String {
    let query = format!("v={}", value.replace('+', "%2B"));
    url::form_urlencoded::parse(query.as_bytes())
        .next()
        .map(|(_, value)| value.into_owned())
        .unwrap_or_default()
}

/// The proxy a gateway request takes, when this process is in a sandbox.
pub fn http() -> Option<ureq::Proxy> {
    let proxy = sandbox_proxy()?;
    ureq::Proxy::new(format!(
        "http://{}:{}@{}:{}",
        proxy.user, proxy.password, proxy.host, proxy.port
    ))
    .ok()
}

/// Open a gateway WebSocket, through the sandbox's proxy when there is one.
pub fn connect(url: &str) -> Result<(WebSocket<MaybeTlsStream<TcpStream>>, Response), Error> {
    let Some(proxy) = sandbox_proxy() else {
        return tungstenite::connect(url);
    };
    let stream = tunnel(&proxy, url)?;
    tungstenite::client_tls(url, stream).map_err(|error| match error {
        tungstenite::HandshakeError::Failure(error) => error,
        tungstenite::HandshakeError::Interrupted(_) => {
            Error::Io(io::Error::from(io::ErrorKind::WouldBlock))
        }
    })
}

fn tunnel(proxy: &Proxy, url: &str) -> io::Result<TcpStream> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, "invalid gateway url");
    let target = Url::parse(url).map_err(|_| invalid())?;
    let host = target.host_str().ok_or_else(invalid)?;
    let port = target.port_or_known_default().ok_or_else(invalid)?;
    let credentials = BASE64_STANDARD.encode(format!("{}:{}", proxy.user, proxy.password));

    let mut stream = TcpStream::connect((proxy.host.as_str(), proxy.port))?;
    write!(
        stream,
        "CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\
         Proxy-Authorization: Basic {credentials}\r\n\r\n"
    )?;

    // Byte by byte: what follows the reply belongs to the gateway.
    let mut reply = Vec::new();
    let mut byte = [0_u8; 1];
    while !reply.ends_with(b"\r\n\r\n") && reply.len() < 8_192 {
        stream.read_exact(&mut byte)?;
        reply.push(byte[0]);
    }
    let reply = String::from_utf8_lossy(&reply);
    let status = reply.lines().next().unwrap_or("");
    if status.split(' ').nth(1) == Some("200") {
        Ok(stream)
    } else {
        Err(io::Error::other(format!(
            "the sandbox proxy refused the gateway connection: {status}"
        )))
    }
}
