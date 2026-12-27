//! `tightbeam artifact-get <artifactId>` reads one artifact row from the
//! gateway's artifact detail route and prints it as JSON.

use crate::accounts_cli::read_json;
use crate::args::Identity;
use crate::dispatch::Endpoint;
use crate::session_connect::{ReadSelection, encode_path};
use std::io::{self, Write};

pub(crate) fn run_artifact_get(
    endpoint: &Endpoint,
    identity: &Identity,
    artifact_id: &str,
) -> Result<(), String> {
    let selection = ReadSelection::for_invocation(endpoint, identity);
    let path = format!("/api/artifacts/{}", encode_path(artifact_id));
    let body = read_json(endpoint, &selection, &path).map_err(|error| error.to_string())?;
    let mut output = io::stdout().lock();
    output
        .write_all(format!("{body}\n").as_bytes())
        .and_then(|()| output.flush())
        .map_err(|error| error.to_string())
}
