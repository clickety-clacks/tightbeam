use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::Path;

pub(crate) fn inspect(args: &[String]) -> Result<(), String> {
    let [provider, path] = args else {
        return Err("usage: tightbeam account-identity <provider> <staged-file>".into());
    };

    let path = Path::new(path);
    let info = std::fs::symlink_metadata(path)
        .map_err(|error| format!("staged credential could not be inspected: {error}"))?;
    if !info.is_file() {
        return Err("staged credential must be a regular file".into());
    }
    let raw = std::fs::read(path)
        .map_err(|error| format!("staged credential could not be read: {error}"))?;
    println!("{}", identity(provider, &raw)?);
    Ok(())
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
