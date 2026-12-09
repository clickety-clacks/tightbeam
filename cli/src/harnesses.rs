use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::attempt_diagnostic::FailurePresentation;
use crate::attempt_diagnostic::command_context::{CatalogOrigin, CommandContext};
use crate::dispatch;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HarnessProjection {
    pub wire_name: String,
    pub install_package: String,
    /// The vendor CLI this harness invokes directly, which the operator installs.
    pub cli_binary: String,
    pub process_markers: Vec<String>,
    pub satellite: bool,
    /// None denotes the pre-descriptor wire format.
    pub providers: Option<Vec<ProviderProjection>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderProjection {
    pub id: String,
    pub command: Option<String>,
    pub ceremony: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Onboarding {
    OpenAiLogin,
    AnthropicOAuth,
    CursorApiKey,
    OpenCodeGoKey,
    NamedOpenAiEndpoint,
    AntigravityNativeLogin,
    #[cfg(test)]
    Fixture,
}

impl Onboarding {
    fn from_descriptor(implementation: &str) -> Option<Self> {
        match implementation {
            "openai-login" => Some(Self::OpenAiLogin),
            "anthropic-oauth" => Some(Self::AnthropicOAuth),
            "cursor-api-key" => Some(Self::CursorApiKey),
            "opencode-go-key" => Some(Self::OpenCodeGoKey),
            "named-openai-endpoint" => Some(Self::NamedOpenAiEndpoint),
            "antigravity-native-login" => Some(Self::AntigravityNativeLogin),
            _ => None,
        }
    }
}

pub(crate) const PACKAGED_REGISTRY: &str = include_str!("../../priv/harness_registry.json");

pub(crate) fn packaged_provider(
    command: &str,
) -> Option<(&'static HarnessProjection, &'static ProviderProjection)> {
    static REGISTRY: OnceLock<HarnessCatalog> = OnceLock::new();
    REGISTRY
        .get_or_init(|| parse_registry(PACKAGED_REGISTRY, true).expect("invalid packaged registry"))
        .harnesses
        .iter()
        .find_map(|harness| {
            harness
                .providers
                .as_ref()?
                .iter()
                .find(|provider| provider.command.as_deref() == Some(command))
                .map(|provider| (harness, provider))
        })
}

pub(crate) fn onboarding(command: &str) -> Option<Onboarding> {
    Onboarding::from_descriptor(packaged_provider(command)?.1.ceremony.as_deref()?)
}

pub(crate) fn onboarding_harness<'a>(
    (packaged, provider): (&'a HarnessProjection, &ProviderProjection),
    live: Option<&'a HarnessCatalog>,
) -> Result<&'a HarnessProjection, String> {
    let Some(live) = live else {
        return Ok(packaged);
    };

    let mut matches = live
        .harnesses
        .iter()
        .filter(|harness| match &harness.providers {
            Some(providers) => providers.contains(provider),
            None => harness.wire_name == packaged.wire_name,
        });
    match (matches.next(), matches.next()) {
        (Some(harness), None) => Ok(harness),
        (None, None)
            if live
                .harnesses
                .iter()
                .all(|harness| harness.providers.is_none()) =>
        {
            Ok(packaged)
        }
        _ => Err(format!(
            "no unique registered harness for the {} onboarding ceremony",
            provider.id
        )),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HarnessCatalog {
    pub harnesses: Vec<HarnessProjection>,
}

impl HarnessCatalog {
    pub fn names(&self) -> Vec<String> {
        self.harnesses
            .iter()
            .map(|harness| harness.wire_name.clone())
            .collect()
    }

    pub fn contains(&self, name: &str) -> bool {
        self.harnesses
            .iter()
            .any(|harness| harness.wire_name == name)
    }

    pub fn satellite_names(&self) -> Vec<String> {
        self.harnesses
            .iter()
            .filter(|harness| harness.satellite)
            .map(|harness| harness.wire_name.clone())
            .collect()
    }

    pub fn validate_satellite(&self, name: &str) -> Result<(), String> {
        match self
            .harnesses
            .iter()
            .find(|harness| harness.wire_name == name)
        {
            Some(harness) if harness.satellite => Ok(()),
            Some(_) => Err(format!(
                "harness is local-only and cannot be assimilated: {name}"
            )),
            None => Err(format!("unsupported harness: {name}")),
        }
    }
}

// The projection cache lives in the org, so it must resolve the org the same way
// the gateway does: this read TIGHTBEAM_HOME only and ignored TIGHTBEAM_BASE_DIR.
fn home_dir() -> PathBuf {
    crate::base_dir::resolve()
}

fn parse(encoded: &str) -> Result<HarnessCatalog, String> {
    parse_registry(encoded, false)
}

fn parse_registry(encoded: &str, include_disabled: bool) -> Result<HarnessCatalog, String> {
    let rows: Vec<Value> = serde_json::from_str(encoded).map_err(|error| error.to_string())?;
    parse_registry_rows(rows, include_disabled)
}

fn parse_registry_rows(rows: Vec<Value>, include_disabled: bool) -> Result<HarnessCatalog, String> {
    let harnesses = rows
        .into_iter()
        .filter(|row| {
            include_disabled || row.get("enabled").and_then(Value::as_bool) != Some(false)
        })
        .map(|row| {
            if row.get("enabled").is_some_and(|value| !value.is_boolean()) {
                return Err("harness enabled capability must be boolean".to_owned());
            }
            let string = |key: &str| {
                row.get(key)
                    .and_then(Value::as_str)
                    .filter(|value| !value.is_empty())
                    .map(str::to_owned)
                    .ok_or_else(|| format!("harness projection missing {key}"))
            };
            let process_markers = row
                .get("process_markers")
                .and_then(Value::as_array)
                .ok_or_else(|| "harness projection missing process_markers".to_owned())?
                .iter()
                .map(|value| {
                    value
                        .as_str()
                        .map(str::to_owned)
                        .ok_or_else(|| "harness process marker is not a string".to_owned())
                })
                .collect::<Result<Vec<_>, _>>()?;
            string("id")?;
            let providers = row.get("providers").map(parse_providers).transpose()?;
            let satellite = match row.get("satellite") {
                None => true,
                Some(value) => value
                    .as_bool()
                    .ok_or("harness satellite capability must be boolean")?,
            };
            Ok(HarnessProjection {
                wire_name: string("wire_name")?,
                install_package: string("install_package")?,
                cli_binary: string("cli_binary")?,
                process_markers,
                satellite,
                providers,
            })
        })
        .collect::<Result<Vec<_>, String>>()?;
    Ok(HarnessCatalog { harnesses })
}

fn parse_providers(value: &Value) -> Result<Vec<ProviderProjection>, String> {
    let rows = value
        .as_array()
        .ok_or("harness providers must be an array")?;
    let mut providers = Vec::new();
    for row in rows {
        let field = |name: &str| {
            row.get(name)
                .map(|value| {
                    value
                        .as_str()
                        .filter(|text| !text.is_empty())
                        .map(str::to_owned)
                        .ok_or_else(|| format!("harness provider {name} must be a nonempty string"))
                })
                .transpose()
        };
        let id = field("id")?.ok_or("harness provider missing id")?;
        let command = field("command")?;
        let ceremony = field("ceremony")?;
        if ceremony.is_some() && command.is_none() {
            return Err("harness provider ceremony missing command".to_owned());
        }
        if providers.iter().any(|existing: &ProviderProjection| {
            existing.id == id || (command.is_some() && existing.command == command)
        }) {
            return Err("duplicate harness provider descriptor".to_owned());
        }
        providers.push(ProviderProjection {
            id,
            command,
            ceremony,
        });
    }
    Ok(providers)
}

pub fn local_registry() -> Result<HarnessCatalog, String> {
    parse(PACKAGED_REGISTRY)
}

pub(crate) enum DoctorCatalog {
    Live(HarnessCatalog),
    Fallback {
        catalog: HarnessCatalog,
        source: &'static str,
        reason: String,
    },
    GatewayError(String),
}

pub(crate) fn load_for_doctor(base_dir: &Path) -> DoctorCatalog {
    let cached = cached_catalog(base_dir);
    let endpoint = match dispatch::discover_from(base_dir) {
        Ok(endpoint) => endpoint,
        Err(reason) => {
            return offline_doctor_catalog(cached, doctor_unavailable(&reason));
        }
    };

    match load_endpoint_for_doctor(&endpoint, base_dir) {
        Ok(live) => DoctorCatalog::Live(live),
        Err(DoctorLoadError::Offline(reason)) => offline_doctor_catalog(cached, reason),
        Err(DoctorLoadError::Gateway(reason)) if cached.is_some() => {
            offline_doctor_catalog(cached, reason)
        }
        Err(DoctorLoadError::Gateway(reason)) => DoctorCatalog::GatewayError(reason),
    }
}

fn cached_catalog(base_dir: &Path) -> Option<HarnessCatalog> {
    let encoded = match fs::read_to_string(base_dir.join("harnesses.json")) {
        Ok(encoded) => encoded,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return None,
        Err(error) => {
            eprintln!(
                "Cached harness catalog unreadable ({:?}); not using it",
                error.kind()
            );
            return None;
        }
    };
    match decode_local_catalog(&encoded) {
        Ok(catalog) => Some(catalog),
        Err(diagnostic) => {
            eprintln!("Cached harness catalog rejected {diagnostic}; not using it");
            None
        }
    }
}

/// Decode a catalog file written to the base directory. The error names only
/// the JSON error class and position, or the row parser's fixed schema text.
fn decode_local_catalog(encoded: &str) -> Result<HarnessCatalog, String> {
    match serde_json::from_str::<Vec<Value>>(encoded) {
        // The row parser's schema errors contain only fixed field names and text.
        Ok(rows) => {
            parse_registry_rows(rows, false).map_err(|reason| format!("(schema): {reason}"))
        }
        Err(error) => Err(format!(
            "({:?}): invalid JSON at line {}, column {}",
            error.classify(),
            error.line(),
            error.column()
        )),
    }
}

fn offline_doctor_catalog(cached: Option<HarnessCatalog>, reason: String) -> DoctorCatalog {
    if let Some(catalog) = cached {
        return DoctorCatalog::Fallback {
            catalog,
            source: "cached catalog",
            reason,
        };
    }

    match local_registry() {
        Ok(catalog) => DoctorCatalog::Fallback {
            catalog,
            source: "embedded registry",
            reason,
        },
        Err(local_reason) => DoctorCatalog::GatewayError(format!(
            "{reason}; local harness registry is invalid: {local_reason}"
        )),
    }
}

enum DoctorLoadError {
    Offline(String),
    Gateway(String),
}

fn load_endpoint_for_doctor(
    endpoint: &dispatch::Endpoint,
    base_dir: &Path,
) -> Result<HarnessCatalog, DoctorLoadError> {
    let context = Some(CommandContext::catalog(CatalogOrigin::Doctor));
    match request_catalog(endpoint, context, base_dir, None) {
        Ok(catalog) => Ok(catalog),
        Err(CatalogRequestFailure::Transport(reason)) => Err(DoctorLoadError::Offline(
            gateway_failure(reason, doctor_unavailable),
        )),
        Err(failure) => Err(DoctorLoadError::Gateway(failure.render(doctor_unavailable))),
    }
}

pub fn load() -> Result<HarnessCatalog, String> {
    load_from_with(&home_dir(), load_from_default_route)
}

#[cfg(test)]
pub fn load_from(base_dir: &Path) -> Result<HarnessCatalog, String> {
    load_from_with(base_dir, || load_from_route(base_dir))
}

fn load_from_with(
    base_dir: &Path,
    fallback: impl FnOnce() -> Result<HarnessCatalog, String>,
) -> Result<HarnessCatalog, String> {
    load_from_with_diagnostics(base_dir, fallback, &mut io::stderr())
}

fn load_from_with_diagnostics(
    base_dir: &Path,
    fallback: impl FnOnce() -> Result<HarnessCatalog, String>,
    diagnostics: &mut impl Write,
) -> Result<HarnessCatalog, String> {
    let path = base_dir.join("harnesses.json");
    match fs::read_to_string(&path) {
        Ok(encoded) => {
            let diagnostic = match decode_local_catalog(&encoded) {
                Ok(catalog) => return Ok(catalog),
                Err(diagnostic) => diagnostic,
            };
            drop(writeln!(
                diagnostics,
                "Local harness catalog rejected {diagnostic}; trying the gateway"
            ));
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.to_string()),
    }

    fallback()
}

#[cfg(test)]
fn load_from_route(base_dir: &Path) -> Result<HarnessCatalog, String> {
    let endpoint = dispatch::discover_from(base_dir).map_err(|reason| unavailable(&reason))?;
    load_endpoint(&endpoint)
}

fn load_from_default_route() -> Result<HarnessCatalog, String> {
    let endpoint = dispatch::discover().map_err(|reason| unavailable(&reason))?;
    load_endpoint(&endpoint)
}

fn load_endpoint(endpoint: &dispatch::Endpoint) -> Result<HarnessCatalog, String> {
    load_endpoint_with_deadline(endpoint, None)
}

fn load_endpoint_with_deadline(
    endpoint: &dispatch::Endpoint,
    deadline: Option<Instant>,
) -> Result<HarnessCatalog, String> {
    let receipt_base = home_dir();
    load_endpoint_with_context_and_deadline(endpoint, None, &receipt_base, deadline)
}

fn load_endpoint_with_context_and_deadline(
    endpoint: &dispatch::Endpoint,
    context: Option<CommandContext>,
    receipt_base: &Path,
    deadline: Option<Instant>,
) -> Result<HarnessCatalog, String> {
    request_catalog_with_deadline(endpoint, context, receipt_base, deadline)
        .map_err(|failure| failure.render(unavailable))
}

fn request_catalog_with_deadline(
    endpoint: &dispatch::Endpoint,
    context: Option<CommandContext>,
    receipt_base: &Path,
    deadline: Option<Instant>,
) -> Result<HarnessCatalog, CatalogRequestFailure> {
    if let Some(deadline) = deadline {
        let endpoint = endpoint.clone();
        let receipt_base = receipt_base.to_path_buf();
        return crate::lease::until(deadline, move |remaining| {
            request_catalog(&endpoint, context, &receipt_base, Some(remaining))
        })
        .map_err(|()| CatalogRequestFailure::LeaseExpired)?;
    }

    request_catalog(endpoint, context, receipt_base, None)
}

enum CatalogRequestFailure {
    LeaseExpired,
    Transport(String),
    Gateway(String),
    Projection(String),
}

impl CatalogRequestFailure {
    fn render(self, wrap: fn(&str) -> String) -> String {
        match self {
            Self::LeaseExpired => harness_lease_expired(),
            Self::Transport(reason) | Self::Gateway(reason) => gateway_failure(reason, wrap),
            Self::Projection(reason) => wrap(&reason),
        }
    }
}

/// Perform one catalog GET and retain only typed attempt evidence. Catalog
/// projection errors remain distinct from transport and gateway failures.
fn request_catalog(
    endpoint: &dispatch::Endpoint,
    context: Option<CommandContext>,
    receipt_base: &Path,
    timeout: Option<Duration>,
) -> Result<HarnessCatalog, CatalogRequestFailure> {
    request_catalog_with_default(
        endpoint,
        context,
        receipt_base,
        timeout,
        dispatch::DEFAULT_GATEWAY_TIMEOUT,
    )
}

fn request_catalog_with_default(
    endpoint: &dispatch::Endpoint,
    context: Option<CommandContext>,
    receipt_base: &Path,
    timeout: Option<Duration>,
    default: Duration,
) -> Result<HarnessCatalog, CatalogRequestFailure> {
    let budget = match timeout {
        Some(timeout) => dispatch::GatewayBudget::Explicit(Some(timeout)),
        None => dispatch::GatewayBudget::Default(default),
    };
    let request = dispatch::gateway_request_with_budget("GET", endpoint, "/harnesses", budget);
    let mut attempt = crate::attempt_diagnostic::observation::begin_gateway_attempt(
        context,
        "GET",
        "/harnesses",
        budget,
    );
    let request =
        crate::attempt_diagnostic::observation::attach_request_id(request, attempt.as_ref());
    let (status, response) = match request.call() {
        Ok(response) => (response.status(), response),
        Err(ureq::Error::Status(status, response)) => (status, response),
        Err(ureq::Error::Transport(error)) => {
            let reason = match attempt.take() {
                Some(attempt) => {
                    let completed = attempt.fail_transport(&error, receipt_base);
                    dispatch::transport_failure_with_attempt(
                        &error,
                        Some(completed.render()),
                        FailurePresentation::Ordinary,
                    )
                }
                None => dispatch::transport_failure(&error),
            };
            return Err(CatalogRequestFailure::Transport(reason));
        }
    };
    if let Some(attempt) = attempt.as_mut() {
        attempt.observe_response(&response);
    }
    let encoded = match response.into_string() {
        Ok(encoded) => encoded,
        Err(error) => {
            let reason = match attempt.take() {
                Some(attempt) => {
                    let completed = attempt.fail_body(&error, receipt_base);
                    dispatch::unreadable_response_with_attempt(
                        status,
                        &error,
                        Some(completed.render()),
                        FailurePresentation::Ordinary,
                    )
                }
                None => dispatch::unreadable_response(status, &error),
            };
            return Err(CatalogRequestFailure::Gateway(reason));
        }
    };
    let completed = attempt
        .take()
        .map(|attempt| attempt.complete_response(status, &encoded));
    let attempt_render = completed.as_ref().map(|completed| completed.render());
    if !(200..300).contains(&status) {
        return Err(CatalogRequestFailure::Gateway(
            dispatch::status_failure_with_attempt(status, &encoded, attempt_render),
        ));
    }

    if let Err(error) = serde_json::from_str::<Value>(&encoded) {
        return Err(CatalogRequestFailure::Gateway(match attempt_render {
            Some(attempt) => dispatch::undecodable_response_with_attempt(
                status,
                &encoded,
                &error,
                Some(attempt),
                FailurePresentation::Ordinary,
            ),
            None => dispatch::undecodable_response_with_attempt(
                status,
                &encoded,
                &error,
                None,
                FailurePresentation::Ordinary,
            ),
        }));
    }
    parse(&encoded).map_err(CatalogRequestFailure::Projection)
}

fn load_with_context(context: Option<CommandContext>) -> Result<HarnessCatalog, String> {
    let receipt_base = home_dir();
    load_from_with(&receipt_base, || {
        let endpoint = dispatch::discover().map_err(|reason| unavailable(&reason))?;
        load_endpoint_with_context_and_deadline(&endpoint, context, &receipt_base, None)
    })
}

pub(crate) fn load_optional(context: Option<CommandContext>) -> Option<HarnessCatalog> {
    match load_with_context(context) {
        Ok(catalog) => Some(catalog),
        Err(reason) => {
            // The same reason other commands print when the catalog is
            // unavailable. Help wording goes first, so a machine JSON line that
            // follows the human line stays whole. Help still renders on stdout.
            eprintln!("tightbeam: harness-specific help is omitted; {reason}");
            None
        }
    }
}

pub(crate) fn catalog_for(
    context: Option<CommandContext>,
    read_only: bool,
) -> Result<HarnessCatalog, String> {
    #[cfg(test)]
    {
        let _ = (context, read_only);
        catalog()
    }
    #[cfg(not(test))]
    {
        if read_only {
            load_with_context(context)
        } else {
            let base = home_dir();
            let endpoint = dispatch::discover().map_err(|reason| unavailable(&reason))?;
            load_endpoint_with_context_and_deadline(&endpoint, context, &base, None)
        }
    }
}

pub(crate) fn load_optional_from(
    endpoint: &dispatch::Endpoint,
    deadline: Instant,
) -> Result<Option<HarnessCatalog>, String> {
    let receipt_base = home_dir();
    let context = Some(CommandContext::catalog(CatalogOrigin::Onboard));
    match request_catalog_with_deadline(endpoint, context, &receipt_base, Some(deadline)) {
        Ok(catalog) => Ok(Some(catalog)),
        // Onboarding already holds a Gateway lease here. The old cache can
        // locate the executable only when the live lookup received no response.
        Err(CatalogRequestFailure::Transport(_)) if Instant::now() < deadline => {
            Ok(cached_catalog(&receipt_base))
        }
        Err(CatalogRequestFailure::Transport(_)) => Err(harness_lease_expired()),
        Err(failure) => Err(failure.render(unavailable)),
    }
}

fn harness_lease_expired() -> String {
    "harness catalog lookup refused because the onboarding lease expired".to_owned()
}

#[cfg(not(test))]
pub fn catalog() -> Result<HarnessCatalog, String> {
    load()
}

#[cfg(test)]
pub fn catalog() -> Result<HarnessCatalog, String> {
    Ok(HarnessCatalog {
        harnesses: [
            ("claude", "claude-agent-acp"),
            ("codex", "codex-acp"),
            ("fixture", "fixture-acp"),
        ]
        .into_iter()
        .map(|(name, marker)| HarnessProjection {
            satellite: true,
            providers: None,
            wire_name: name.to_owned(),
            install_package: format!("{name}-package"),
            cli_binary: name.to_owned(),
            process_markers: vec![marker.to_owned()],
        })
        .collect(),
    })
}

/// Dispatch's two readings with this module's wording on the sentence. The JSON line
/// stays whole on its own line after it, so nothing is appended to that line.
fn gateway_failure(failure: String, wrap: fn(&str) -> String) -> String {
    match failure.split_once('\n') {
        Some((human, machine)) => format!("{}\n{machine}", wrap(human)),
        None => wrap(&failure),
    }
}

fn unavailable(reason: &str) -> String {
    format!("harness checks unavailable: {reason}; run tightbeam doctor")
}

fn doctor_unavailable(reason: &str) -> String {
    format!("harness checks unavailable: {reason}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn round_trips_every_consumed_field() {
        let catalog = parse(
            r#"[{"id":"third","wire_name":"third","install_package":"pkg","cli_binary":"third-cli","process_markers":["marker"]}]"#,
        )
        .unwrap();
        assert_eq!(catalog.names(), vec!["third"]);
        assert_eq!(catalog.harnesses[0].install_package, "pkg");
        assert_eq!(catalog.harnesses[0].cli_binary, "third-cli");
        assert_eq!(catalog.harnesses[0].process_markers, vec!["marker"]);
        assert_eq!(catalog.harnesses[0].providers, None);
        assert!(catalog.harnesses[0].satellite);
    }

    #[test]
    fn additive_descriptors_preserve_exact_ids_and_locality() {
        let encoded = r#"[
          {"id":"third","wire_name":"Third-Adapter","install_package":"pkg","cli_binary":"third-cli",
           "process_markers":["marker"],"satellite":false,
           "providers":[{"id":"Third.Provider/1","command":"third-provider","ceremony":"future-flow"}]},
          {"id":"disabled","enabled":false}
        ]"#;
        let catalog = parse(encoded).unwrap();
        assert_eq!(catalog.names(), vec!["Third-Adapter"]);
        assert!(catalog.satellite_names().is_empty());
        assert!(
            catalog
                .validate_satellite("Third-Adapter")
                .unwrap_err()
                .contains("local-only")
        );
        assert_eq!(
            catalog.harnesses[0].providers.as_ref().unwrap()[0],
            ProviderProjection {
                id: "Third.Provider/1".to_owned(),
                command: Some("third-provider".to_owned()),
                ceremony: Some("future-flow".to_owned()),
            }
        );
        assert!(onboarding("third-provider").is_none());
        assert!(parse(&encoded.replace("false,", "\"false\",")).is_err());
    }

    #[test]
    fn onboarding_resolves_descriptor_or_the_legacy_adapter() {
        let bundled = local_registry().unwrap();
        let command = bundled.harnesses[0].providers.as_ref().unwrap()[0]
            .command
            .as_deref()
            .unwrap();
        let packaged = packaged_provider(command).unwrap();
        let legacy = parse(
            &serde_json::json!([{
                "id": packaged.0.wire_name,
                "wire_name": packaged.0.wire_name,
                "install_package": "pkg",
                "cli_binary": "legacy-executable",
                "process_markers": [],
            }])
            .to_string(),
        )
        .unwrap();
        assert_eq!(
            onboarding_harness(packaged, Some(&legacy))
                .unwrap()
                .cli_binary,
            "legacy-executable"
        );
        assert_eq!(
            onboarding_harness(packaged, None).unwrap().cli_binary,
            packaged.0.cli_binary
        );

        let live = parse(&serde_json::json!([{
            "id": "third",
            "wire_name": "new-adapter",
            "install_package": "pkg",
            "cli_binary": "live-executable",
            "process_markers": [],
            "providers": [{"id": packaged.1.id, "command": command, "ceremony": packaged.1.ceremony}],
        }]).to_string()).unwrap();
        assert_eq!(
            onboarding_harness(packaged, Some(&live))
                .unwrap()
                .cli_binary,
            "live-executable"
        );
        let mut incompatible = live.clone();
        incompatible.harnesses[0].providers = Some(vec![]);
        assert!(onboarding_harness(packaged, Some(&incompatible)).is_err());
        assert_eq!(onboarding("cursor"), Some(Onboarding::CursorApiKey));
        assert!(!local_registry().unwrap().contains("cursor"));
    }

    #[test]
    fn shipped_local_registry_is_available_before_any_gateway_boot() {
        let catalog = local_registry().unwrap();
        assert_eq!(catalog.names(), vec!["claude", "codex", "pi"]);
        assert_eq!(catalog.harnesses[0].cli_binary, "claude");
        assert_eq!(catalog.harnesses[1].cli_binary, "codex");
        assert_eq!(catalog.harnesses[2].cli_binary, "pi");
    }

    #[test]
    fn doctor_uses_the_local_registry_when_no_gateway_has_ever_run() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam-doctor-no-gateway-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));

        match load_for_doctor(&root) {
            DoctorCatalog::Fallback { catalog, .. } => {
                assert_eq!(catalog.names(), vec!["claude", "codex", "pi"]);
            }
            _ => panic!("an absent gateway must use the shipped local registry"),
        }

        assert!(!root.exists());
    }

    #[test]
    fn only_non_doctor_unavailability_points_to_doctor() {
        assert_eq!(
            doctor_unavailable("auth failed"),
            "harness checks unavailable: auth failed"
        );
        assert_eq!(
            unavailable("auth failed"),
            "harness checks unavailable: auth failed; run tightbeam doctor"
        );
    }

    /// A projection with no `cli_binary` is rejected rather than treated as a harness
    /// with no CLI prerequisite. Skipping the check for a harness whose projection is
    /// old is precisely the fail-open that let a satellite assimilate cleanly and then
    /// die on `claude: command not found` (#76).
    #[test]
    fn a_projection_without_a_cli_binary_is_rejected_rather_than_probed_loosely() {
        assert!(
            parse(
                r#"[{"id":"third","wire_name":"third","install_package":"pkg","process_markers":[]}]"#
            )
            .unwrap_err()
            .contains("missing cli_binary")
        );
    }

    #[test]
    fn a_cached_projection_without_an_id_uses_the_live_route() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam-missing-harness-id-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&root).unwrap();
        fs::write(
            root.join("harnesses.json"),
            r#"[{"wire_name":"cached","install_package":"pkg","cli_binary":"cached-cli","process_markers":[]}]"#,
        )
        .unwrap();

        let live = r#"[{"id":"live","wire_name":"live","install_package":"live-pkg","cli_binary":"live-cli","process_markers":[]}]"#;
        let catalog = load_from_with(&root, || parse(live)).unwrap();

        assert_eq!(catalog.names(), vec!["live"]);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn explicit_base_dir_projection_is_authoritative() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam-harnesses-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&root).unwrap();
        fs::write(
            root.join("harnesses.json"),
            r#"[{"id":"third","wire_name":"third","install_package":"pkg","cli_binary":"third-cli","process_markers":["third-marker"]}]"#,
        )
        .unwrap();
        let catalog = load_from(&root).unwrap();
        assert_eq!(catalog.names(), vec!["third"]);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn missing_file_uses_the_route_loader_contract() {
        let encoded = r#"[{"id":"route","wire_name":"route","install_package":"route-pkg","cli_binary":"route-cli","process_markers":["route-marker"]}]"#;
        let root = std::env::temp_dir().join("tightbeam-missing-harness-projection");
        let catalog = load_from_with(&root, || parse(encoded)).unwrap();
        assert_eq!(catalog.names(), vec!["route"]);
        assert_eq!(catalog.harnesses[0].install_package, "route-pkg");
    }

    #[test]
    fn malformed_file_uses_the_live_route_loader_contract() {
        let root = std::env::temp_dir().join(format!(
            "tightbeam-malformed-harnesses-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&root).unwrap();
        let encoded = r#"[{"id":"route","wire_name":"route","install_package":"route-pkg","cli_binary":"route-cli","process_markers":["route-marker"]}]"#;
        for (malformed, expected) in [
            (
                r#"[{"id":"private-catalog-marker""#,
                "(Eof): invalid JSON at line 1",
            ),
            (
                r#"[{"id":"broken","enabled":"private-catalog-marker"}]"#,
                "(schema): harness enabled capability must be boolean",
            ),
            (
                r#"[{"id":"broken","process_markers":[],"providers":[{"id":"private-catalog-marker"},{"id":"private-catalog-marker"}]}]"#,
                "(schema): duplicate harness provider descriptor",
            ),
        ] {
            fs::write(root.join("harnesses.json"), malformed).unwrap();
            let mut diagnostics = Vec::new();
            let catalog =
                load_from_with_diagnostics(&root, || parse(encoded), &mut diagnostics).unwrap();
            assert_eq!(catalog.names(), vec!["route"]);
            let diagnostics = String::from_utf8(diagnostics).unwrap();
            assert!(diagnostics.contains(expected), "{diagnostics}");
            assert!(!diagnostics.contains("private-catalog-marker"));
        }

        let mut unwritable = fs::File::open("/dev/null").unwrap();
        let catalog =
            load_from_with_diagnostics(&root, || parse(encoded), &mut unwritable).unwrap();
        assert_eq!(catalog.harnesses[0].install_package, "route-pkg");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn malformed_projection_is_rejected_instead_of_inventing_a_catalog() {
        assert!(
            parse(r#"[{"id":"broken"}]"#)
                .unwrap_err()
                .contains("missing process_markers")
        );
    }

    #[test]
    fn expired_ceremony_harness_lookup_refuses_before_network_io() {
        let endpoint = dispatch::Endpoint {
            base: "http://127.0.0.1:1".to_owned(),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };
        let error =
            load_endpoint_with_deadline(&endpoint, Some(Instant::now() - Duration::from_millis(1)))
                .unwrap_err();

        assert!(error.contains("onboarding lease expired"), "{error}");
    }

    #[test]
    fn a_silent_catalog_lookup_returns_the_observed_timeout() {
        use std::io::{BufRead, BufReader};
        use std::net::TcpListener;
        use std::sync::mpsc;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = dispatch::Endpoint {
            base: format!("http://{}", listener.local_addr().unwrap()),
            token: "test-token".to_owned(),
            origin: dispatch::Origin::Provisioned,
        };
        let (release, held) = mpsc::channel();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut request_line = String::new();
            let mut stream = BufReader::new(stream);
            stream.read_line(&mut request_line).unwrap();
            assert!(request_line.starts_with("GET /harnesses "));
            held.recv_timeout(Duration::from_secs(5)).unwrap();
        });

        let base =
            std::env::temp_dir().join(format!("tightbeam-catalog-deadline-{}", std::process::id()));
        let result = request_catalog_with_default(
            &endpoint,
            Some(CommandContext::catalog(CatalogOrigin::Doctor)),
            &base,
            None,
            Duration::from_millis(200),
        );
        release.send(()).unwrap();
        server.join().unwrap();
        let Err(CatalogRequestFailure::Transport(error)) = result else {
            panic!("expected catalog transport timeout");
        };
        std::fs::remove_dir_all(base).unwrap();
        let (human, machine) = error.split_once('\n').unwrap();
        assert!(human.contains("timed out"), "{human}");
        let machine: Value = serde_json::from_str(machine).unwrap();
        assert_eq!(machine["attempt"]["diagnostic"]["cause"], "request_timeout");
        assert_eq!(machine["attempt"]["receipt"], "recorded");
    }

    #[test]
    fn a_refused_catalog_lookup_keeps_the_status_and_whole_error() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let body = r#"{"error":{"code":"forbidden","message":"not yours","requestId":"req-9","diagnostic":{"kind":"denial"},"apiToken":"tbc_leaked","extra":7}}"#;
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0u8; 4096];
            let _ = stream.read(&mut request);
            write!(stream, "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
        });
        let endpoint = dispatch::Endpoint {
            base: format!("http://{address}"),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };

        let error = load_endpoint(&endpoint).unwrap_err();
        server.join().unwrap();

        let (human, machine) = error.split_once('\n').expect("two readings");
        assert_eq!(
            human,
            "harness checks unavailable: forbidden: not yours (req-9); run tightbeam doctor"
        );
        let machine: Value = serde_json::from_str(machine).unwrap();
        assert_eq!(
            machine,
            serde_json::json!({
                "ok": false,
                "httpStatus": 403,
                "error": {
                    "code": "forbidden",
                    "message": "not yours",
                    "requestId": "req-9",
                    "diagnostic": {"kind": "denial"},
                    "apiToken": "[REDACTED:secret_field]",
                    "extra": 7
                }
            })
        );
    }

    #[test]
    fn a_no_attempt_catalog_decode_failure_keeps_status_and_redacts_body() {
        use std::io::{Read, Write};

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let body = "not JSON; Authorization: Bearer fixtureSENTINEL";
        let body_bytes = body.len();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0u8; 4096];
            let _ = stream.read(&mut request);
            write!(
                stream,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(), body
            )
            .unwrap();
        });
        let endpoint = dispatch::Endpoint {
            base: format!("http://{address}"),
            token: "tbc_test".to_owned(),
            origin: crate::dispatch::Origin::Provisioned,
        };

        let error = match request_catalog(&endpoint, None, &std::env::temp_dir(), None) {
            Err(CatalogRequestFailure::Gateway(error)) => error,
            _ => panic!("expected malformed catalog response"),
        };
        server.join().unwrap();

        assert!(!error.contains("fixtureSENTINEL"), "{error}");
        let (human, machine) = error.split_once('\n').expect("two readings");
        assert!(human.contains("HTTP 200"), "{human}");
        let machine: Value = serde_json::from_str(machine).unwrap();
        assert_eq!(machine["ok"], false);
        assert_eq!(machine["httpStatus"], 200);
        assert_eq!(machine["error"]["code"], "response_undecodable");
        assert_eq!(machine["error"]["bodyBytes"], body_bytes);
        assert_eq!(
            machine["error"]["body"],
            "not JSON; Authorization: Bearer [REDACTED:secret_field]"
        );
    }
}
