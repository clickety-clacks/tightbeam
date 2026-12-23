//! The last step of a sandboxed launch, already inside the sandbox: enter the
//! workdir, put granted loopback ports within reach, and become the command.

use std::fs;
use std::io;
use std::net::{Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::os::unix::fs::symlink;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::Command;

use super::proxy;

pub const FLAG: &str = "--inside";
const USAGE: &str = "usage: tightbeam sandbox-exec --inside <workdir> <real workdir> <ports> \
                     -- <command>...";

/// The granted `host:port` entries that name the host's own loopback.
pub fn loopback_ports(domains: &[String]) -> String {
    let ports: Vec<&str> = domains
        .iter()
        .map(String::as_str)
        .filter(|entry| loopback(entry).is_some())
        .collect();
    ports.join(",")
}

fn loopback(entry: &str) -> Option<Vec<SocketAddr>> {
    let (host, port) = entry.rsplit_once(':')?;
    let port = port.parse().ok()?;
    let v4 = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let v6 = SocketAddr::from((Ipv6Addr::LOCALHOST, port));
    match host {
        "127.0.0.1" => Some(vec![v4]),
        "[::1]" => Some(vec![v6]),
        "localhost" => Some(vec![v4, v6]),
        _ => None,
    }
}

pub fn run(args: &[String]) -> Result<i32, String> {
    let [workdir, real_workdir, ports, separator, program, rest @ ..] = args else {
        return Err(USAGE.into());
    };
    if separator != "--" {
        return Err(USAGE.into());
    }
    link_workdir(Path::new(workdir), Path::new(real_workdir))
        .map_err(|error| format!("could not link {workdir} to {real_workdir}: {error}"))?;
    std::env::set_current_dir(workdir)
        .map_err(|error| format!("could not enter {workdir}: {error}"))?;
    relay_loopback(ports)?;

    // The runtime exempts every private network from its proxy, though nothing
    // else leads there. Only the agent's own loopback servers need no proxy.
    let error = Command::new(program)
        .args(rest)
        .env("NO_PROXY", "localhost,127.0.0.1,::1")
        .env("no_proxy", "localhost,127.0.0.1,::1")
        .exec();
    Err(format!("{program} could not start: {error}"))
}

/// The harness and its tools know a workdir that is a link by the link's name.
fn link_workdir(workdir: &Path, real: &Path) -> io::Result<()> {
    if workdir.exists() {
        return Ok(());
    }
    if let Some(parent) = workdir.parent() {
        fs::create_dir_all(parent)?;
    }
    symlink(real, workdir)
}

/// The sandbox has a loopback of its own, so a granted port on the host's is
/// served here and carried to the host through the allowlist proxy. Many
/// programs connect to a loopback address directly whatever proxy is set.
fn relay_loopback(ports: &str) -> Result<(), String> {
    let mut listeners = Vec::new();
    for entry in ports.split(',').filter(|entry| !entry.is_empty()) {
        for (index, address) in loopback(entry).ok_or(USAGE)?.into_iter().enumerate() {
            match TcpListener::bind(address) {
                Ok(listener) => listeners.push((entry.to_owned(), listener)),
                // `localhost` also means ::1 where the host has IPv6.
                Err(_) if index > 0 => {}
                Err(error) => return Err(format!("could not serve {entry}: {error}")),
            }
        }
    }
    if listeners.is_empty() {
        return Ok(());
    }

    // This process has one thread, so the child may go on running Rust.
    match unsafe { libc::fork() } {
        -1 => Err(format!(
            "could not start the loopback relay: {}",
            io::Error::last_os_error()
        )),
        0 => {
            detach_stdio();
            let threads: Vec<_> = listeners
                .into_iter()
                .map(|(entry, listener)| std::thread::spawn(move || serve(&entry, &listener)))
                .collect();
            for thread in threads {
                let _ = thread.join();
            }
            std::process::exit(0);
        }
        _ => Ok(()),
    }
}

/// The command's output must end when the command does.
fn detach_stdio() {
    unsafe {
        let null = libc::open(c"/dev/null".as_ptr(), libc::O_RDWR);
        for descriptor in 0..=2 {
            libc::dup2(null, descriptor);
        }
    }
}

fn serve(entry: &str, listener: &TcpListener) {
    for client in listener.incoming().flatten() {
        let entry = entry.to_owned();
        std::thread::spawn(move || {
            if let Ok(server) = proxy::tunnel(&entry) {
                let _ = carry(client, server);
            }
        });
    }
}

fn carry(client: TcpStream, server: TcpStream) -> io::Result<()> {
    let (mut from_client, mut to_server) = (client.try_clone()?, server.try_clone()?);
    let upload = std::thread::spawn(move || {
        let _ = io::copy(&mut from_client, &mut to_server);
        let _ = to_server.shutdown(Shutdown::Write);
    });
    let (mut from_server, mut to_client) = (server, client);
    let _ = io::copy(&mut from_server, &mut to_client);
    let _ = to_client.shutdown(Shutdown::Write);
    let _ = upload.join();
    Ok(())
}
