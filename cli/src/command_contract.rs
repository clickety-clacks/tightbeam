//! The wire command description, embedded from `priv/wire_commands.json`.
//!
//! The server reads the same file (`Tightbeam.Wire.CommandContract`). Each entry
//! describes one dispatch verb: who may call it, whether it takes a typed target,
//! the state classes its handler emits, and its parameters with types and CLI
//! spellings. Authorisation is not described; it stays on the server.
//!
//! This reader is as strict as the server's: anything it does not understand is
//! refused and named, so the two cannot silently read the file differently.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

use serde_json::{Map, Value};

pub(crate) const PACKAGED_COMMANDS: &str = include_str!("../../priv/wire_commands.json");

const VERSION: u64 = 1;
/// Every name becomes a server atom or a CLI word; both readers cap it the same way.
const MAX_NAME_LENGTH: usize = 64;
const MAX_POSITIONAL: u64 = 99;
const TARGET_KINDS: &[&str] = &["sessionKey", "role", "userId"];
const COMMAND_FIELDS: &[&str] = &[
    "surface",
    "callers",
    "target",
    "effects",
    "params",
    "exactlyOne",
    "strict",
];
const REQUIRED_COMMAND_FIELDS: &[&str] = &["surface", "callers", "target", "effects", "params"];
const PARAM_FIELDS: &[&str] = &[
    "type",
    "flag",
    "positional",
    "required",
    "handler",
    "substrateOnly",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Surface {
    Cli,
    ServerOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Caller {
    Session,
    Organization,
    Device,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TargetSpec {
    None,
    Typed { kinds: Vec<String>, required: bool },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ParamType {
    String,
    Boolean,
    Integer,
    Object,
    Array,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ParamSpec {
    pub wire: String,
    pub param_type: ParamType,
    /// The CLI flag, without `--`. Defaults to the kebab-case wire name for a
    /// caller parameter of a CLI command that is not positional.
    pub flag: Option<String>,
    /// 1 is the first argument after the command name.
    pub positional: Option<usize>,
    pub required: bool,
    /// The server handler's key for this parameter.
    pub handler: String,
    /// Filled by the substrate; callers never send it.
    pub substrate_only: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CommandSpec {
    pub verb: String,
    pub surface: Surface,
    pub callers: Vec<Caller>,
    pub target: TargetSpec,
    pub effects: Vec<String>,
    pub params: BTreeMap<String, ParamSpec>,
    pub exactly_one: Vec<Vec<String>>,
    /// Refuses parameters (and CLI flags) it does not describe.
    pub strict: bool,
}

/// Every described command, by wire verb, from the description this CLI was
/// built with.
pub(crate) fn commands() -> &'static BTreeMap<String, CommandSpec> {
    static COMMANDS: OnceLock<BTreeMap<String, CommandSpec>> = OnceLock::new();
    COMMANDS.get_or_init(|| parse(PACKAGED_COMMANDS).expect("invalid packaged wire commands"))
}

pub(crate) fn parse(text: &str) -> Result<BTreeMap<String, CommandSpec>, String> {
    let document: Value =
        serde_json::from_str(text).map_err(|error| format!("not JSON: {error}"))?;
    let document = document
        .as_object()
        .ok_or("expected an object with version and commands")?;
    match document.get("version").and_then(Value::as_u64) {
        Some(VERSION) => {}
        Some(other) => {
            return Err(format!(
                "unsupported version {other}; this reader understands {VERSION}"
            ));
        }
        None => return Err("expected an object with version and commands".to_owned()),
    }
    let commands = document
        .get("commands")
        .and_then(Value::as_object)
        .ok_or("expected an object with version and commands")?;
    only_fields(document, &["version", "commands"], "document")?;

    commands
        .iter()
        .map(|(verb, spec)| Ok((verb.clone(), command(verb, spec)?)))
        .collect()
}

/// The router's name for a wire parameter: `messageId` becomes `message_id`.
pub(crate) fn router_key(wire: &str) -> String {
    let mut key = String::with_capacity(wire.len() + 4);
    for character in wire.chars() {
        if character.is_ascii_uppercase() {
            key.push('_');
            key.push(character.to_ascii_lowercase());
        } else {
            key.push(character);
        }
    }
    key
}

fn command(verb: &str, spec: &Value) -> Result<CommandSpec, String> {
    if !verb_name(verb) {
        return Err(format!("{verb:?}: not a wire verb name"));
    }
    let spec = spec
        .as_object()
        .ok_or_else(|| format!("{verb}: expected an object"))?;
    only_fields(spec, COMMAND_FIELDS, verb)?;
    required_fields(spec, REQUIRED_COMMAND_FIELDS, verb)?;

    let surface = match spec["surface"].as_str() {
        Some("cli") => Surface::Cli,
        Some("server-only") => Surface::ServerOnly,
        _ => {
            return Err(format!(
                "{verb}.surface: {} is not cli or server-only",
                spec["surface"]
            ));
        }
    };
    let callers = callers(&spec["callers"], verb)?;
    let target = target(&spec["target"], verb)?;
    let effects = strings(&spec["effects"], &format!("{verb}.effects"))?;
    let params = params(&spec["params"], surface, verb)?;
    let exactly_one = exactly_one(spec.get("exactlyOne"), &params, verb)?;
    let strict = match spec.get("strict") {
        None => false,
        Some(Value::Bool(strict)) => *strict,
        Some(_) => return Err(format!("{verb}.strict: expected a boolean")),
    };

    Ok(CommandSpec {
        verb: verb.to_owned(),
        surface,
        callers,
        target,
        effects,
        params,
        exactly_one,
        strict,
    })
}

fn verb_name(verb: &str) -> bool {
    if verb.len() > MAX_NAME_LENGTH {
        return false;
    }
    let mut characters = verb.chars();
    characters
        .next()
        .is_some_and(|first| first.is_ascii_lowercase())
        && characters.all(|character| {
            character.is_ascii_lowercase()
                || character.is_ascii_digit()
                || character == '-'
                || character == '_'
        })
}

fn only_fields(map: &Map<String, Value>, allowed: &[&str], path: &str) -> Result<(), String> {
    let unknown: Vec<&str> = map
        .keys()
        .map(String::as_str)
        .filter(|key| !allowed.contains(key))
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    if unknown.is_empty() {
        Ok(())
    } else {
        Err(format!("{path}: unknown field(s) {}", unknown.join(", ")))
    }
}

fn required_fields(map: &Map<String, Value>, required: &[&str], path: &str) -> Result<(), String> {
    let missing: Vec<&str> = required
        .iter()
        .copied()
        .filter(|field| !map.contains_key(*field))
        .collect();
    if missing.is_empty() {
        Ok(())
    } else {
        Err(format!("{path}: missing field(s) {}", missing.join(", ")))
    }
}

fn unique(values: &[String], path: &str) -> Result<(), String> {
    if values.iter().collect::<BTreeSet<_>>().len() == values.len() {
        Ok(())
    } else {
        Err(format!("{path}: repeated value"))
    }
}

fn strings(value: &Value, path: &str) -> Result<Vec<String>, String> {
    let values = value
        .as_array()
        .and_then(|values| {
            values
                .iter()
                .map(|value| value.as_str().map(str::to_owned))
                .collect::<Option<Vec<_>>>()
        })
        .ok_or_else(|| format!("{path}: expected a list of strings"))?;
    unique(&values, path)?;
    Ok(values)
}

fn callers(value: &Value, verb: &str) -> Result<Vec<Caller>, String> {
    let path = format!("{verb}.callers");
    let values = strings(value, &path)?;
    if values.is_empty() {
        return Err(format!("{path}: expected a non-empty list"));
    }
    values
        .iter()
        .map(|caller| match caller.as_str() {
            "session" => Ok(Caller::Session),
            "organization" => Ok(Caller::Organization),
            "device" => Ok(Caller::Device),
            other => Err(format!(
                "{path}: {other:?} is not one of session, organization, device"
            )),
        })
        .collect()
}

fn target(value: &Value, verb: &str) -> Result<TargetSpec, String> {
    let path = format!("{verb}.target");
    if value.as_str() == Some("none") {
        return Ok(TargetSpec::None);
    }
    let target = value
        .as_object()
        .ok_or_else(|| format!("{path}: expected \"none\" or an object, got {value}"))?;
    only_fields(target, &["kinds", "required"], &path)?;
    required_fields(target, &["kinds", "required"], &path)?;
    let invalid = || {
        format!(
            "{path}: expected kinds (a non-empty list of {}) and required (a boolean)",
            TARGET_KINDS.join(", ")
        )
    };
    let kinds = strings(&target["kinds"], &format!("{path}.kinds"))?;
    if kinds.is_empty()
        || kinds
            .iter()
            .any(|kind| !TARGET_KINDS.contains(&kind.as_str()))
    {
        return Err(invalid());
    }
    let required = target["required"].as_bool().ok_or_else(invalid)?;
    Ok(TargetSpec::Typed { kinds, required })
}

fn params(
    value: &Value,
    surface: Surface,
    verb: &str,
) -> Result<BTreeMap<String, ParamSpec>, String> {
    let params = value
        .as_object()
        .ok_or_else(|| format!("{verb}.params: expected an object"))?;
    let parsed = params
        .iter()
        .map(|(wire, spec)| {
            Ok((
                wire.clone(),
                param(wire, spec, surface, &format!("{verb}.params.{wire}"))?,
            ))
        })
        .collect::<Result<BTreeMap<_, _>, String>>()?;

    distinct(
        parsed.values().filter_map(|param| param.flag.clone()),
        &format!("{verb}.params: flag"),
    )?;
    distinct(
        parsed
            .values()
            .filter_map(|param| param.positional.map(|index| index.to_string())),
        &format!("{verb}.params: positional"),
    )?;
    positions(&parsed, verb)?;
    distinct(
        parsed.keys().map(|wire| router_key(wire)),
        &format!("{verb}.params: underscored name"),
    )?;
    Ok(parsed)
}

/// Positions run 1, 2, 3 with no gap, and a required one never follows an
/// optional one, so the CLI can tell which positional word is which.
fn positions(params: &BTreeMap<String, ParamSpec>, verb: &str) -> Result<(), String> {
    let mut positional: Vec<&ParamSpec> = params
        .values()
        .filter(|param| param.positional.is_some())
        .collect();
    positional.sort_by_key(|param| param.positional);
    for (index, param) in positional.iter().enumerate() {
        if param.positional != Some(index + 1) {
            return Err(format!(
                "{verb}.params: positions must run 1, 2, 3 with no gap"
            ));
        }
        if param.required && index > 0 && !positional[index - 1].required {
            return Err(format!(
                "{verb}.params: a required position cannot follow an optional one"
            ));
        }
    }
    Ok(())
}

fn distinct(values: impl Iterator<Item = String>, path: &str) -> Result<(), String> {
    let mut seen = BTreeSet::new();
    for value in values {
        if !seen.insert(value.clone()) {
            return Err(format!("{path} {value:?} is used twice"));
        }
    }
    Ok(())
}

fn param(wire: &str, spec: &Value, surface: Surface, path: &str) -> Result<ParamSpec, String> {
    if !wire_name(wire) {
        return Err(format!(
            "{path}: wire names are lowerCamelCase, no two capitals together"
        ));
    }
    let spec = spec
        .as_object()
        .ok_or_else(|| format!("{path}: expected an object"))?;
    only_fields(spec, PARAM_FIELDS, path)?;
    required_fields(spec, &["type"], path)?;

    let param_type = match spec["type"].as_str() {
        Some("string") => ParamType::String,
        Some("boolean") => ParamType::Boolean,
        Some("integer") => ParamType::Integer,
        Some("object") => ParamType::Object,
        Some("array") => ParamType::Array,
        _ => {
            return Err(format!(
                "{path}.type: {} is not one of array, boolean, integer, object, string",
                spec["type"]
            ));
        }
    };
    let expected = |field: &str, what: &str| format!("{path}.{field}: expected {what}");
    let flag = match spec.get("flag") {
        None => None,
        Some(Value::String(flag)) if flag_name(flag) => Some(flag.clone()),
        Some(_) => return Err(expected("flag", "a kebab-case flag")),
    };
    let positional = match spec.get("positional") {
        None => None,
        Some(value) => match value.as_u64() {
            Some(index) if (1..=MAX_POSITIONAL).contains(&index) => Some(index as usize),
            _ => {
                return Err(expected(
                    "positional",
                    &format!("an integer from 1 to {MAX_POSITIONAL}"),
                ));
            }
        },
    };
    let required = match spec.get("required") {
        None => None,
        Some(Value::Bool(required)) => Some(*required),
        Some(_) => return Err(expected("required", "a boolean")),
    };
    let handler = match spec.get("handler") {
        None => None,
        Some(Value::String(handler)) if handler_name(handler) => Some(handler.clone()),
        Some(_) => return Err(expected("handler", "an underscored name")),
    };
    let substrate_only = match spec.get("substrateOnly") {
        None => false,
        Some(Value::Bool(substrate_only)) => *substrate_only,
        Some(_) => return Err(expected("substrateOnly", "a boolean")),
    };
    let cli_spelling = flag.is_some() || positional.is_some();
    if cli_spelling && flag.is_some() && positional.is_some() {
        return Err(format!("{path}: flag and positional are exclusive"));
    }
    if param_type == ParamType::Boolean && positional.is_some() {
        return Err(format!("{path}: a boolean is a flag, never a position"));
    }
    if substrate_only && (cli_spelling || required == Some(true)) {
        return Err(format!(
            "{path}: a substrate-only parameter has no CLI spelling and is never required"
        ));
    }
    if surface == Surface::ServerOnly && cli_spelling {
        return Err(format!("{path}: a server-only command has no CLI spelling"));
    }

    let key = router_key(wire);
    let flag = match (flag, positional, substrate_only, surface) {
        (None, None, false, Surface::Cli) => Some(key.replace('_', "-")),
        (flag, ..) => flag,
    };
    Ok(ParamSpec {
        wire: wire.to_owned(),
        param_type,
        flag,
        positional,
        required: required == Some(true),
        handler: handler.unwrap_or(key),
        substrate_only,
    })
}

/// lowerCamelCase with no two capitals together, so the server's underscoring and
/// [`router_key`] agree on every accepted name.
fn wire_name(wire: &str) -> bool {
    if wire.len() > MAX_NAME_LENGTH {
        return false;
    }
    let mut previous_upper = false;
    let mut characters = wire.chars();
    characters
        .next()
        .is_some_and(|first| first.is_ascii_lowercase())
        && characters.all(|character| {
            let upper = character.is_ascii_uppercase();
            let valid = (upper && !previous_upper)
                || character.is_ascii_lowercase()
                || character.is_ascii_digit();
            previous_upper = upper;
            valid
        })
}

fn flag_name(flag: &str) -> bool {
    flag.len() <= MAX_NAME_LENGTH
        && flag.split('-').enumerate().all(|(index, part)| {
            !part.is_empty()
                && part
                    .chars()
                    .all(|character| character.is_ascii_lowercase() || character.is_ascii_digit())
                && (index > 0 || part.starts_with(|character: char| character.is_ascii_lowercase()))
        })
}

fn handler_name(name: &str) -> bool {
    if name.len() > MAX_NAME_LENGTH {
        return false;
    }
    let mut characters = name.chars();
    characters
        .next()
        .is_some_and(|first| first.is_ascii_lowercase())
        && characters.all(|character| {
            character.is_ascii_lowercase() || character.is_ascii_digit() || character == '_'
        })
}

fn exactly_one(
    value: Option<&Value>,
    params: &BTreeMap<String, ParamSpec>,
    verb: &str,
) -> Result<Vec<Vec<String>>, String> {
    let path = format!("{verb}.exactlyOne");
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let groups = value
        .as_array()
        .ok_or_else(|| format!("{path}: expected a list of groups"))?;
    groups
        .iter()
        .map(|group| {
            let group = strings(group, &path).map_err(|error| {
                if error.ends_with("repeated value") {
                    error
                } else {
                    format!("{path}: expected lists of at least two parameter names")
                }
            })?;
            if group.len() < 2 {
                return Err(format!(
                    "{path}: expected lists of at least two parameter names"
                ));
            }
            for wire in &group {
                match params.get(wire) {
                    None => return Err(format!("{path}: names an undeclared parameter")),
                    Some(param) if param.substrate_only || param.required => {
                        return Err(format!(
                            "{path}: members must be optional caller parameters"
                        ));
                    }
                    Some(_) => {}
                }
            }
            Ok(group)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::args;
    use crate::dispatch::build_request;

    fn valid() -> Value {
        serde_json::json!({
            "version": 1,
            "commands": {
                "example-verb": {
                    "surface": "cli",
                    "callers": ["session", "organization"],
                    "target": "none",
                    "effects": [],
                    "params": {
                        "workItemId": {"type": "string"},
                        "reviews": {"type": "string", "handler": "reviews_assignment_id"},
                        "at": {"type": "integer", "required": true},
                        "subject": {"type": "string", "positional": 1},
                        "turnSeq": {"type": "integer", "substrateOnly": true},
                        "all": {"type": "boolean", "flag": "every"}
                    },
                    "exactlyOne": [["workItemId", "all"]]
                }
            }
        })
    }

    fn parse_value(document: &Value) -> Result<BTreeMap<String, CommandSpec>, String> {
        parse(&document.to_string())
    }

    #[test]
    fn invalid_caller_lists_keep_the_specific_validation_error() {
        for (callers, expected) in [
            (serde_json::json!(["session", "session"]), "repeated value"),
            (
                serde_json::json!(["session", false]),
                "expected a list of strings",
            ),
            (serde_json::json!([]), "expected a non-empty list"),
        ] {
            let mut document = valid();
            document["commands"]["example-verb"]["callers"] = callers;
            assert_eq!(
                parse_value(&document).unwrap_err(),
                format!("example-verb.callers: {expected}")
            );
        }
    }

    #[test]
    fn packaged_description_parses_and_describes_harklight_retry() {
        let command = &commands()["harklight-retry"];
        assert_eq!(command.surface, Surface::Cli);
        assert_eq!(command.callers, vec![Caller::Session, Caller::Organization]);
        assert_eq!(command.target, TargetSpec::None);
        assert!(command.effects.is_empty());
        // An existing command stays lenient until it is explicitly switched.
        assert!(!command.strict);
        assert_eq!(
            command.exactly_one,
            vec![vec!["all", "messageId", "handle"]]
        );
        let flags: Vec<(&str, Option<&str>, &str)> = command
            .params
            .values()
            .map(|param| {
                (
                    param.wire.as_str(),
                    param.flag.as_deref(),
                    param.handler.as_str(),
                )
            })
            .collect();
        assert_eq!(
            flags,
            vec![
                ("all", Some("all"), "all"),
                ("handle", Some("session"), "handle"),
                ("messageId", Some("message"), "message_id"),
            ]
        );
    }

    #[test]
    fn parameter_defaults_come_from_the_wire_name() {
        let commands = parse_value(&valid()).unwrap();
        let params = &commands["example-verb"].params;
        let work_item = &params["workItemId"];
        assert_eq!(work_item.flag.as_deref(), Some("work-item-id"));
        assert_eq!(work_item.handler, "work_item_id");
        assert!(!work_item.required && !work_item.substrate_only);
        assert_eq!(params["subject"].flag, None);
        assert_eq!(params["subject"].positional, Some(1));
        assert_eq!(params["turnSeq"].flag, None);
        assert_eq!(params["turnSeq"].handler, "turn_seq");
        assert_eq!(params["reviews"].handler, "reviews_assignment_id");
        assert!(params["at"].required);
        assert_eq!(params["all"].flag.as_deref(), Some("every"));
    }

    #[test]
    fn anything_the_reader_does_not_understand_is_refused_and_named() {
        type Change = fn(&mut Value);
        let cases: Vec<(Change, &str)> = vec![
            (|d| d["version"] = 2.into(), "unsupported version 2"),
            (
                |d| d["extra"] = true.into(),
                "document: unknown field(s) extra",
            ),
            (
                |d| d["commands"]["example-verb"]["owner"] = "x".into(),
                "example-verb: unknown field(s) owner",
            ),
            (
                |d| {
                    d["commands"]["example-verb"]
                        .as_object_mut()
                        .unwrap()
                        .remove("effects");
                },
                "example-verb: missing field(s) effects",
            ),
            (
                |d| d["commands"]["example-verb"]["surface"] = "web".into(),
                "example-verb.surface",
            ),
            (
                |d| d["commands"]["example-verb"]["callers"] = serde_json::json!(["anyone"]),
                "example-verb.callers",
            ),
            (
                |d| d["commands"]["example-verb"]["callers"] = serde_json::json!([]),
                "example-verb.callers",
            ),
            (
                |d| {
                    d["commands"]["example-verb"]["target"] =
                        serde_json::json!({"kinds": ["host"], "required": false})
                },
                "example-verb.target",
            ),
            (
                |d| d["commands"]["example-verb"]["params"]["at"]["type"] = "time".into(),
                "example-verb.params.at.type",
            ),
            (
                |d| d["commands"]["example-verb"]["params"]["at"]["default"] = 0.into(),
                "example-verb.params.at: unknown field(s) default",
            ),
            (
                |d| {
                    d["commands"]["example-verb"]["params"]["Bad_name"] =
                        serde_json::json!({"type": "string"})
                },
                "lowerCamelCase",
            ),
            (
                |d| d["commands"]["example-verb"]["params"]["all"]["flag"] = "work-item-id".into(),
                "flag \"work-item-id\" is used twice",
            ),
            (
                |d| d["commands"]["example-verb"]["params"]["subject"]["flag"] = "subject".into(),
                "flag and positional are exclusive",
            ),
            (
                |d| d["commands"]["example-verb"]["params"]["turnSeq"]["flag"] = "turn-seq".into(),
                "substrate-only",
            ),
            (
                |d| {
                    d["commands"]["example-verb"]["exactlyOne"] =
                        serde_json::json!([["workItemId", "missing"]])
                },
                "undeclared parameter",
            ),
            (
                |d| {
                    d["commands"]["example-verb"]["exactlyOne"] =
                        serde_json::json!([["workItemId", "at"]])
                },
                "optional caller parameters",
            ),
            (
                |d| d["commands"]["example-verb"]["surface"] = "server-only".into(),
                "server-only command has no CLI",
            ),
            (
                |d| d["commands"]["example-verb"]["strict"] = "yes".into(),
                "example-verb.strict: expected a boolean",
            ),
        ];
        for (change, reason) in cases {
            let mut document = valid();
            change(&mut document);
            match parse_value(&document) {
                Err(message) => assert!(message.contains(reason), "{reason}: got {message}"),
                Ok(_) => panic!("{reason}: accepted"),
            }
        }
        assert!(parse("{").unwrap_err().starts_with("not JSON"));
    }

    /// The server reader runs the same cases (test/wire_command_contract_test.exs),
    /// so the two readers accept exactly the same documents.
    #[test]
    fn shared_reader_cases_are_accepted_or_refused_as_recorded() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../test/fixtures/wire_commands_reader_cases.json"
        ))
        .unwrap();
        for case in fixture["cases"].as_array().unwrap() {
            let mut document = fixture["base"].clone();
            for set in case
                .get("sets")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
            {
                let path = set["path"].as_array().unwrap();
                let (last, parents) = path.split_last().unwrap();
                let mut target = &mut document;
                for key in parents {
                    target = &mut target[key.as_str().unwrap()];
                }
                target[last.as_str().unwrap()] = set["value"].clone();
            }
            assert_eq!(
                parse_value(&document).is_ok(),
                case["accepted"].as_bool().unwrap(),
                "{}",
                case["case"]
            );
        }
    }

    #[test]
    fn router_key_matches_server_underscoring() {
        assert_eq!(router_key("messageId"), "message_id");
        assert_eq!(router_key("all"), "all");
        assert_eq!(router_key("afterMs2"), "after_ms2");
        assert_eq!(router_key("a1B"), "a1_b");
        assert!(!wire_name("fooHTTP"));
    }

    fn sample_arg(param_type: ParamType) -> &'static str {
        match param_type {
            ParamType::String => "fixture",
            ParamType::Boolean => "",
            ParamType::Integer => "1",
            ParamType::Object => "{\"fixture\":true}",
            ParamType::Array => "[\"fixture\"]",
        }
    }

    fn sample_wire(param_type: ParamType) -> Value {
        match param_type {
            ParamType::String => "fixture".into(),
            ParamType::Boolean => true.into(),
            ParamType::Integer => 1.into(),
            ParamType::Object => serde_json::json!({"fixture": true}),
            ParamType::Array => serde_json::json!(["fixture"]),
        }
    }

    fn sample_param(command: &CommandSpec, param: &ParamSpec) -> Value {
        if command.verb == "accounts" && param.wire == "action" {
            "verify".into()
        } else {
            sample_wire(param.param_type)
        }
    }

    /// The argv a caller types for `chosen`, built only from the description.
    fn described_argv(command: &CommandSpec, chosen: &[&ParamSpec]) -> Vec<String> {
        let mut positional: Vec<&ParamSpec> = chosen
            .iter()
            .copied()
            .filter(|param| param.positional.is_some())
            .collect();
        positional.sort_by_key(|param| param.positional);
        // Flags first, so a presence flag is followed by a positional when there is
        // one: the tokenizer must not take that word as the flag's value.
        let mut argv = vec![command.verb.clone()];
        if command.verb == "decision-requests-catchup" {
            argv.extend(["--as-user".to_owned(), "contract".to_owned()]);
        }
        for param in chosen {
            if let Some(flag) = &param.flag {
                argv.push(format!("--{flag}"));
                if param.param_type != ParamType::Boolean {
                    argv.push(sample_arg(param.param_type).to_owned());
                }
            }
        }
        argv.extend(
            positional
                .iter()
                .map(|param| sample_param(command, param).as_str().map(str::to_owned)
                    .unwrap_or_else(|| sample_arg(param.param_type).to_owned())),
        );
        argv
    }

    fn emitted(argv: Vec<String>) -> Result<Value, String> {
        let catalog = crate::harnesses::catalog().unwrap();
        let command = args::parse_with_catalog(argv, &catalog)?;
        let request = build_request(&command)?;
        assert_eq!(request.path, "/agent/dispatch");
        Ok(serde_json::from_str(&request.body_json).unwrap())
    }

    /// Every described CLI command is proven against the real parser and request
    /// builder: each exactlyOne choice emits exactly the described wire parameters
    /// with their described types, identity flags pass through, and an unknown flag,
    /// a missing choice or a doubled choice is refused.
    #[test]
    fn each_described_cli_command_parses_and_emits_as_described() {
        for command in commands()
            .values()
            .filter(|command| command.surface == Surface::Cli)
        {
            let verb = &command.verb;
            assert_eq!(
                command.target,
                TargetSpec::None,
                "{verb}: extend this proof for typed targets"
            );
            let callable: Vec<&ParamSpec> = command
                .params
                .values()
                .filter(|param| !param.substrate_only)
                .collect();
            let required: Vec<&ParamSpec> = callable
                .iter()
                .copied()
                .filter(|param| param.required)
                .collect();
            let mut choices: Vec<Vec<&ParamSpec>> = vec![required.clone()];
            for group in &command.exactly_one {
                choices = choices
                    .into_iter()
                    .flat_map(|chosen| {
                        group.iter().map(move |wire| {
                            let mut chosen = chosen.clone();
                            chosen.push(&command.params[wire]);
                            chosen
                        })
                    })
                    .collect();
            }

            for chosen in &choices {
                let argv = described_argv(command, chosen);
                let body =
                    emitted(argv.clone()).unwrap_or_else(|error| panic!("{argv:?}: {error}"));
                assert_eq!(body["verb"], Value::from(verb.as_str()), "{argv:?}");
                let expected: Map<String, Value> = chosen
                    .iter()
                    .map(|param| (param.wire.clone(), sample_param(command, param)))
                    .collect();
                assert_eq!(body["params"], Value::Object(expected), "{argv:?}");
                for field in TARGET_KINDS {
                    assert!(
                        body.get(*field).is_none(),
                        "{argv:?} emitted a typed target"
                    );
                }

                if verb == "decision-requests-catchup" {
                    assert_eq!(body["asUser"], "contract");
                    for flag in ["--as-process", "--as"] {
                        let mut with_identity = argv.clone();
                        with_identity.extend([flag.to_owned(), "contract".to_owned()]);
                        assert!(emitted(with_identity).is_err(), "{verb} accepted {flag}");
                    }
                } else {
                    for (flag, field) in [
                        ("--as-process", "asProcess"),
                        ("--as-user", "asUser"),
                        ("--as", "as"),
                    ] {
                        let mut with_identity = argv.clone();
                        with_identity.extend([flag.to_owned(), "contract".to_owned()]);
                        let body = emitted(with_identity).unwrap();
                        assert_eq!(body[field], Value::from("contract"), "{verb} {flag}");
                    }
                }

                let mut mistyped = argv.clone();
                mistyped.extend(["--not-a-described-flag".to_owned(), "x".to_owned()]);
                assert!(
                    emitted(mistyped).is_err(),
                    "{argv:?} accepted an unknown flag"
                );
            }

            // Every subset of a group other than a single member is refused, with
            // the required parameters and every other group satisfied.
            for (index, group) in command.exactly_one.iter().enumerate() {
                assert!(group.len() < 16, "{verb}: group too large to enumerate");
                let mut satisfied = required.clone();
                for (other, members) in command.exactly_one.iter().enumerate() {
                    if other != index {
                        satisfied.push(&command.params[&members[0]]);
                    }
                }
                for mask in 0u32..(1 << group.len()) {
                    if mask.count_ones() == 1 {
                        continue;
                    }
                    let mut chosen = satisfied.clone();
                    chosen.extend(
                        group
                            .iter()
                            .enumerate()
                            .filter(|(bit, _)| mask & (1 << bit) != 0)
                            .map(|(_, wire)| &command.params[wire]),
                    );
                    let argv = described_argv(command, &chosen);
                    assert!(emitted(argv.clone()).is_err(), "{argv:?} accepted");
                }
            }

            for param in &required {
                let without: Vec<&ParamSpec> = choices[0]
                    .iter()
                    .copied()
                    .filter(|chosen| chosen.wire != param.wire)
                    .collect();
                let argv = described_argv(command, &without);
                assert!(
                    emitted(argv.clone()).is_err(),
                    "{argv:?} accepted without {}",
                    param.wire
                );
            }
        }
    }
}
