//! Test-only provider base URLs: `TIGHTBEAM_TEST_PROVIDER_BASE_URLS`.
//!
//! The CLI half of the gateway setting of the same name
//! (`lib/tightbeam/provider_endpoints.ex`, registered in `docs/feature-flags.md`).
//! End-to-end runs point Tightbeam at a local fake model server. Unset, which is the
//! shipped default and what production uses, every URL is returned unchanged.
//!
//! The value is comma-separated `provider=base-url` pairs. `anthropic` replaces
//! `https://api.anthropic.com`; `openai` replaces `https://api.openai.com` and
//! `https://chatgpt.com`; `gemini` is accepted for the gateway's Antigravity launch.

pub(crate) const ENV: &str = "TIGHTBEAM_TEST_PROVIDER_BASE_URLS";

const VENDOR_ORIGINS: &[(&str, &[&str])] = &[
    ("anthropic", &["https://api.anthropic.com"]),
    ("openai", &["https://api.openai.com", "https://chatgpt.com"]),
    ("gemini", &["https://generativelanguage.googleapis.com"]),
];

/// The URL to call for a vendor URL written in the code.
pub(crate) fn url(vendor_url: &str) -> Result<String, String> {
    let Some(value) = std::env::var_os(ENV) else {
        return Ok(vendor_url.to_owned());
    };
    let value = value
        .into_string()
        .map_err(|raw| format!("{ENV} is not valid UTF-8: {raw:?}"))?;
    rewrite(&value, vendor_url)
}

fn rewrite(value: &str, vendor_url: &str) -> Result<String, String> {
    let mut seen: Vec<&str> = Vec::new();
    let mut rewritten = None;
    for pair in value
        .split(',')
        .map(str::trim)
        .filter(|pair| !pair.is_empty())
    {
        let invalid = || {
            format!(
                "{ENV} must be comma-separated provider=http(s)-base-url pairs with providers \
                 from anthropic, openai, gemini, each at most once; got {pair:?}"
            )
        };
        let (provider, base) = pair.split_once('=').ok_or_else(invalid)?;
        let origins = VENDOR_ORIGINS
            .iter()
            .find(|(name, _)| *name == provider)
            .map(|(_, origins)| *origins)
            .ok_or_else(invalid)?;
        let parsed =
            url::Url::parse(base).map_err(|error| format!("{} ({error})", invalid()))?;
        if !matches!(parsed.scheme(), "http" | "https")
            || parsed.host_str().is_none_or(str::is_empty)
            || seen.contains(&provider)
        {
            return Err(invalid());
        }
        seen.push(provider);
        let base = base.trim_end_matches('/');
        for origin in origins {
            match vendor_url.strip_prefix(origin) {
                Some(rest) if rest.is_empty() || rest.starts_with('/') => {
                    rewritten = Some(format!("{base}{rest}"));
                }
                _ => {}
            }
        }
    }
    Ok(rewritten.unwrap_or_else(|| vendor_url.to_owned()))
}
