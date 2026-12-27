//! `tightbeam artifact-get <artifactId>` reads one artifact row from the
//! gateway's artifact detail route and prints it as JSON.

use crate::accounts_cli::read_json;
use crate::args::Identity;
use crate::dispatch::Endpoint;
use crate::session_connect::{ReadSelection, encode_path, is_org_credential};
use std::io::{self, Write};

pub(crate) fn run_artifact_get(
    endpoint: &Endpoint,
    identity: &Identity,
    artifact_id: &str,
) -> Result<(), String> {
    // The same selection as `accounts show`: --as-user needs an organization
    // credential rather than being dropped on a session credential.
    if matches!(identity, Identity::User(_)) && !is_org_credential(endpoint) {
        return Err("--as-user for artifact-get requires an organization credential".into());
    }
    let selection = ReadSelection::for_invocation(endpoint, identity);
    let path = format!("/api/artifacts/{}", encode_path(artifact_id));
    let body = read_json(endpoint, &selection, &path).map_err(|error| error.to_string())?;
    let mut output = io::stdout().lock();
    output
        .write_all(format!("{body}\n").as_bytes())
        .and_then(|()| output.flush())
        .map_err(|error| error.to_string())
}
