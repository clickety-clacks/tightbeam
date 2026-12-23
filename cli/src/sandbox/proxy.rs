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

impl Proxy {
    fn authorization(&self) -> String {
        let credentials = format!("{}:{}", self.user, self.password);
        format!("Basic {}", BASE64_STANDARD.encode(credentials))
    }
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

/// What the proxy needs on a plain HTTP request to this address. ureq gives a
/// proxy its credentials only when it opens a tunnel, as it does for HTTPS.
pub fn http_authorization(base: &str) -> Option<String> {
    let proxy = sandbox_proxy()?;
    base.starts_with("http://").then(|| proxy.authorization())
}

/// Open a gateway WebSocket, through the sandbox's proxy when there is one.
pub fn connect(url: &str) -> Result<(WebSocket<MaybeTlsStream<TcpStream>>, Response), Error> {
    let Some(proxy) = sandbox_proxy() else {
        return tungstenite::connect(url);
    };
    let target = Url::parse(url).ok();
    let target = target.as_ref().and_then(|url| {
        let port = url.port_or_known_default()?;
        Some(format!("{}:{port}", url.host_str()?))
    });
    let target =
        target.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid gateway url"))?;
    let stream = connect_through(&proxy, &target)?;
    tungstenite::client_tls(url, stream).map_err(|error| match error {
        tungstenite::HandshakeError::Failure(error) => error,
        tungstenite::HandshakeError::Interrupted(_) => {
            Error::Io(io::Error::from(io::ErrorKind::WouldBlock))
        }
    })
}

/// Open a connection to `host:port` through the sandbox's proxy.
pub fn tunnel(target: &str) -> io::Result<TcpStream> {
    let proxy = sandbox_proxy().ok_or(io::ErrorKind::NotConnected)?;
    connect_through(&proxy, target)
}

fn connect_through(proxy: &Proxy, target: &str) -> io::Result<TcpStream> {
    let credentials = proxy.authorization();

    let mut stream = TcpStream::connect((proxy.host.as_str(), proxy.port))?;
    write!(
        stream,
        "CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\
         Proxy-Authorization: {credentials}\r\n\r\n"
    )?;

    // Byte by byte: what follows the reply belongs to the target.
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
            "the sandbox proxy refused {target}: {status}"
        )))
    }
}
