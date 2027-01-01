use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

pub(crate) fn inspect(args: &[String]) -> Result<(), String> {
    let (args, api_key) = split_kind(args);
    let [provider, path] = args else {
        return Err("usage: tightbeam account-identity <provider> <staged-file>".into());
    };

    let raw = read_staged(Path::new(path))?;
    let mut result = staged_identity(provider, &raw, api_key)?;
    result["stagedSha256"] = json!(format!("{:x}", Sha256::digest(&raw)));
    println!("{result}");
    Ok(())
}

pub(crate) fn promote(args: &[String]) -> Result<(), String> {
    let (args, api_key) = split_kind(args);
    let [provider, staged, destination, expected] = args else {
        return Err(
            "usage: tightbeam account-promote <provider> <staged-file> <destination> <sha256>"
                .into(),
        );
    };

    let raw = read_staged(Path::new(staged))?;
    if format!("{:x}", Sha256::digest(&raw)) != *expected {
        return Err("staged credential changed after verification".into());
    }
    staged_identity(provider, &raw, api_key)?;
    let record = std::str::from_utf8(&raw).map_err(|error| {
        format!(
            "staged credential is not UTF-8 (invalid byte at offset {})",
            error.valid_up_to()
        )
    })?;
    write_credential(destination, record)
}

fn split_kind(args: &[String]) -> (&[String], bool) {
    match args.split_last() {
        Some((flag, rest)) if flag == "--api-key" => (rest, true),
        _ => (args, false),
    }
}

fn staged_identity(provider: &str, raw: &[u8], api_key: bool) -> Result<Value, String> {
    if !api_key {
        return identity(provider, raw);
    }

    let valid = match provider {
        "openai" => {
            let record: Value = serde_json::from_slice(raw)
                .map_err(|error| json_record_error("staged API key", &error))?;
            nonblank(&record["OPENAI_API_KEY"]).is_some()
        }
        "anthropic" => {
            let key = std::str::from_utf8(raw).map_err(|error| {
                format!(
                    "staged API key is not UTF-8 (invalid byte at offset {})",
                    error.valid_up_to()
                )
            })?;
            !key.trim().is_empty() && !key.trim().starts_with('{')
        }
        _ => false,
    };

    if valid {
        Ok(json!({"identityKey": null, "identityReason": "not_exposed_by_provider"}))
    } else {
        Err("staged API key is incomplete".to_owned())
    }
}

fn read_staged(path: &Path) -> Result<Vec<u8>, String> {
    let info = std::fs::symlink_metadata(path)
        .map_err(|error| format!("staged credential could not be inspected: {error}"))?;
    if !info.is_file() {
        return Err("staged credential must be a regular file".into());
    }
    std::fs::read(path).map_err(|error| format!("staged credential could not be read: {error}"))
}

/// Names the decoder class and position only: the record holds credential bytes.
fn json_record_error(what: &str, error: &serde_json::Error) -> String {
    format!(
        "{what} is not a valid JSON record ({:?} at line {}, column {})",
        error.classify(),
        error.line(),
        error.column()
    )
}

fn identity(provider: &str, raw: &[u8]) -> Result<Value, String> {
    let record: Value = serde_json::from_slice(raw)
        .map_err(|error| json_record_error("staged credential", &error))?;
    let account = match provider {
        "openai" => {
            let tokens = &record["tokens"];
            if nonblank(&tokens["access_token"]).is_none()
                || nonblank(&tokens["refresh_token"]).is_none()
            {
                return Err("staged Codex credential is incomplete".into());
            }
            nonblank(&tokens["account_id"])
        }
        "anthropic" => {
            let oauth = &record["claudeAiOauth"];
            if nonblank(&oauth["accessToken"]).is_none()
                || nonblank(&oauth["refreshToken"]).is_none()
            {
                return Err("staged Claude credential is incomplete".into());
            }
            // The subscription credential record does not expose an account ID.
            None
        }
        _ => return Err("unsupported staged credential provider".into()),
    };

    Ok(match account {
        Some(account) => {
            let mut hash = Sha256::new();
            hash.update(provider.as_bytes());
            hash.update([0]);
            hash.update(account.as_bytes());
            // This established field selects a workspace; it does not identify
            // an individual user within that workspace. Keep the legacy key
            // for existing sign-in checks, but never claim account membership.
            json!({"identityKey": format!("{:x}", hash.finalize()), "identityReason": null,
                   "identityScope": "workspace"})
        }
        None => json!({"identityKey": null, "identityReason": "not_exposed_by_provider"}),
    })
}

fn nonblank(value: &Value) -> Option<&str> {
    value.as_str().filter(|value| !value.trim().is_empty())
}

/// Replace the credential without ever leaving a partial or shared one behind.
///
/// Write-then-rename because the alternative is truncating the only copy of a credential and
/// then failing to fill it: Claude Code reads this same file, and a half-written record is
/// not a degraded login but a destroyed one.
///
/// The staging path is UNIQUE PER WRITER and created `O_EXCL`. A fixed name was a race with
/// two teeth: two probes renewing at once could hold the same inode, one renaming it into
/// place while the other wrote through its descriptor — modifying the live credential
/// non-atomically — and `.mode(0o600)` is ignored for a file that already exists, so a
/// pre-existing permissive staging file would have received the secret.
fn write_credential(credential_path: &str, json: &str) -> Result<(), String> {
    let path = std::path::Path::new(credential_path);
    let directory = path.parent().unwrap_or_else(|| std::path::Path::new("."));
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().to_string())
        .unwrap_or_else(|| "credentials".to_owned());
    let temporary = directory.join(format!(
        ".{name}.renewing.{}.{}",
        std::process::id(),
        now_ms()
    ));

    let staged = (|| -> Result<(), String> {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temporary)
            .map_err(|error| format!("could not stage the renewed credential: {error}"))?;
        file.write_all(json.as_bytes())
            .map_err(|error| format!("could not write the renewed credential: {error}"))?;
        file.sync_all()
            .map_err(|error| format!("could not flush the renewed credential: {error}"))
    })();

    // Every failure path removes the staging file, including the ones that fail BEFORE the
    // rename. A leftover holding a live token is a secret lying around under a predictable
    // name, and the next writer would collide with it.
    if let Err(reason) = staged {
        let _ = std::fs::remove_file(&temporary);
        return Err(reason);
    }

    if let Err(error) = std::fs::rename(&temporary, path) {
        let _ = std::fs::remove_file(&temporary);
        return Err(format!("could not install the renewed credential: {error}"));
    }

    // Durability of the REPLACEMENT, not just of the bytes: without this the rename can be
    // lost across a crash and the file reverts to the spent token it just replaced.
    if let Ok(handle) = std::fs::File::open(directory) {
        let _ = handle.sync_all();
    }

    Ok(())
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn staged_api_keys_are_validated_without_exposing_an_identity() {
        let reason = json!({"identityKey": null, "identityReason": "not_exposed_by_provider"});
        assert_eq!(
            staged_identity("openai", br#"{"OPENAI_API_KEY":"fixture"}"#, true).unwrap(),
            reason
        );
        assert_eq!(
            staged_identity("anthropic", b"fixture-key", true).unwrap(),
            reason
        );
        assert!(
            staged_identity("openai", br#"{"tokens":{"access_token":"fixture"}}"#, true).is_err()
        );
        assert!(staged_identity("anthropic", br#"{"claudeAiOauth":{}}"#, true).is_err());
        assert_eq!(
            staged_identity("anthropic", b"fixture\xffkey", true).unwrap_err(),
            "staged API key is not UTF-8 (invalid byte at offset 7)"
        );
    }

    #[test]
    fn promotion_refuses_a_changed_stage_and_keeps_the_previous_record() {
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!("account-promote-{}", std::process::id()));
        std::fs::create_dir(&root).unwrap();
        let stage = root.join("stage");
        let installed = root.join("installed");
        let raw = br#"{"tokens":{"access_token":"fixture-a","refresh_token":"fixture-r"}}"#;
        std::fs::write(&stage, raw).unwrap();
        std::fs::write(&installed, "previous").unwrap();

        let mut args = vec![
            "openai".to_owned(),
            stage.to_string_lossy().into_owned(),
            installed.to_string_lossy().into_owned(),
            "wrong digest".to_owned(),
        ];
        assert!(promote(&args).is_err());
        assert_eq!(std::fs::read(&installed).unwrap(), b"previous");

        args[3] = format!("{:x}", Sha256::digest(raw));
        promote(&args).unwrap();
        assert_eq!(std::fs::read(&installed).unwrap(), raw);
        assert_eq!(
            std::fs::metadata(&installed).unwrap().permissions().mode() & 0o777,
            0o600
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn credential_identity_exposes_only_a_hash_or_a_closed_unknown_reason() {
        let codex = br#"{"tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account-fixture"}}"#;
        let expected = format!("{:x}", Sha256::digest(b"openai\0account-fixture"));
        assert_eq!(
            identity("openai", codex).unwrap(),
            json!({"identityKey": expected, "identityReason": null, "identityScope": "workspace"})
        );
        let claude =
            br#"{"claudeAiOauth":{"accessToken":"fixture-access","refreshToken":"fixture-refresh"}}"#;
        assert_eq!(
            identity("anthropic", claude).unwrap(),
            json!({"identityKey": null, "identityReason": "not_exposed_by_provider"})
        );
        assert!(identity("openai", br#"{"tokens":{}}"#).is_err());
        assert!(identity("anthropic", b"invalid fixture").is_err());
    }
}
