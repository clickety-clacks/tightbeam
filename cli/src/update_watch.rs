//! The program behind the `tightbeam/updates` sentinel the gateway ships and
//! supervises. It compares the latest published release with the running gateway
//! and posts one event per newer version; the gateway wakes Main from that event.
//! It never installs anything.

use std::io;
use std::path::Path;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::args::{Command, Identity};
use crate::dispatch;

const POLL: Duration = Duration::from_secs(60 * 60);
/// A post fails while the gateway is still starting or installing its adapters, or
/// has no Main to wake yet.
const POST_RETRY: Duration = Duration::from_secs(10);

struct Release {
    version: String,
    url: String,
}

/// Runs until the gateway closes this process's stdin, which it does when it stops
/// the sentinel or ends itself. A failed check is one log line and waits for the
/// next poll.
pub(crate) fn run() -> Result<(), String> {
    let setting =
        |name: &str| dispatch::env_setting(name).ok_or_else(|| format!("{name} is not set"));
    let base_dir = setting("TIGHTBEAM_BASE_DIR")?;
    let process = setting("TIGHTBEAM_AS_PROCESS")?;
    let running = setting("TIGHTBEAM_RUNNING_VERSION")?;
    let feed = setting("TIGHTBEAM_UPDATE_FEED_URL")?;

    let (open, gateway) = mpsc::channel::<()>();
    std::thread::spawn(move || {
        let _ = io::copy(&mut io::stdin(), &mut io::sink());
        drop(open);
    });

    loop {
        let next_poll = Instant::now() + POLL;
        match newer_release(&feed, &running) {
            Ok(None) => {}
            Ok(Some(release)) => {
                let mut reported = false;
                while let Err(error) = post(Path::new(&base_dir), &process, &release) {
                    if !reported {
                        eprintln!("could not post {} yet: {error}", release.version);
                        reported = true;
                    }
                    if Instant::now() + POST_RETRY >= next_poll {
                        break;
                    }
                    if closed_within(&gateway, POST_RETRY) {
                        return Ok(());
                    }
                }
            }
            Err(error) => eprintln!("could not check for a new release: {error}"),
        }
        if closed_within(
            &gateway,
            next_poll.saturating_duration_since(Instant::now()),
        ) {
            return Ok(());
        }
    }
}

fn closed_within(gateway: &Receiver<()>, wait: Duration) -> bool {
    gateway.recv_timeout(wait) != Err(RecvTimeoutError::Timeout)
}

fn newer_release(feed: &str, running: &str) -> Result<Option<Release>, String> {
    let response = ureq::AgentBuilder::new()
        .timeout(Duration::from_secs(30))
        .build()
        .get(feed)
        .call()
        .map_err(|error| error.to_string())?;
    let release: Value =
        serde_json::from_reader(response.into_reader()).map_err(|error| error.to_string())?;
    // A candidate, or a release withdrawn after it was published.
    if release["draft"] == true || release["prerelease"] == true {
        return Ok(None);
    }
    let text = |key: &str| {
        release[key]
            .as_str()
            .ok_or_else(|| format!("the release feed has no {key}"))
    };
    let (tag, url) = (text("tag_name")?, text("html_url")?);
    let version = tag.strip_prefix('v').unwrap_or(tag);
    let newer = parts(version)? > parts(running)?;
    Ok(newer.then(|| Release {
        version: version.to_owned(),
        url: url.to_owned(),
    }))
}

/// `MAJOR.MINOR.PATCH+BUILD` in comparison order. Semantic versioning ignores what
/// follows the `+`, but here it is the build number that tells two releases of one
/// version apart.
fn parts(version: &str) -> Result<[u64; 4], String> {
    let numbers = version
        .split_once('+')
        .map(|(release, build)| release.split('.').chain([build]))
        .and_then(|fields| {
            fields
                .map(|field| field.parse().ok())
                .collect::<Option<Vec<u64>>>()
        });
    numbers
        .and_then(|numbers| numbers.try_into().ok())
        .ok_or_else(|| format!("{version} is not a MAJOR.MINOR.PATCH+BUILD version"))
}

fn post(base_dir: &Path, process: &str, release: &Release) -> Result<(), String> {
    let request = dispatch::build_request(&Command::SentinelPost {
        identity: Identity::Process(process.to_owned()),
        event: "tightbeam/updates/available".to_owned(),
        key: release.version.clone(),
        details: vec![
            format!("version={}", release.version),
            format!("url={}", release.url),
        ],
    })?;
    dispatch::send_to(&dispatch::discover_from(base_dir)?, &request).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::parts;

    #[test]
    fn versions_order_by_number_and_then_by_build() {
        let ordered = [
            "0.1.9+9000",
            "0.1.18+999",
            "0.1.18+8571",
            "0.2.0+1",
            "1.0.0+1",
        ];
        for pair in ordered.windows(2) {
            assert!(
                parts(pair[0]).unwrap() < parts(pair[1]).unwrap(),
                "{pair:?}"
            );
        }
        for unreadable in [
            "0.1.18",
            "0.1+5",
            "0.1.18.2+5",
            "0.1.18-build.5",
            "0.1.18+x",
        ] {
            assert!(parts(unreadable).is_err(), "{unreadable}");
        }
    }
}
