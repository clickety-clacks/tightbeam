use serde_json::{Value, json};
use sha2::{Digest, Sha256};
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
    let record = std::str::from_utf8(&raw).map_err(|_| "staged credential is not UTF-8")?;
    crate::catalog_probe::write_credential(destination, record)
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
        "openai" => serde_json::from_slice::<Value>(raw)
            .ok()
            .is_some_and(|record| nonblank(&record["OPENAI_API_KEY"]).is_some()),
        "anthropic" => std::str::from_utf8(raw)
            .is_ok_and(|key| !key.trim().is_empty() && !key.trim().starts_with('{')),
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

fn identity(provider: &str, raw: &[u8]) -> Result<Value, String> {
    let record: Value = serde_json::from_slice(raw)
        .map_err(|_| "staged credential is not a valid JSON record".to_owned())?;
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
            json!({"identityKey": format!("{:x}", hash.finalize()), "identityReason": null})
        }
        None => json!({"identityKey": null, "identityReason": "not_exposed_by_provider"}),
    })
}

fn nonblank(value: &Value) -> Option<&str> {
    value.as_str().filter(|value| !value.trim().is_empty())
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
            json!({"identityKey": expected, "identityReason": null})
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
