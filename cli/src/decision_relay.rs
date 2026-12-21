// `tightbeam decision-relay --as-user <owner> --state-dir <dir>` puts the
// decision requests Tightbeam files while every coordinator is held onto the
// owner's Harklight, with no model and no agent turn. The gateway starts one
// per admin user when Tightbeam has Harklight configured.
//
// Reads go through this CLI's own owner-scoped commands (decision-watch,
// decision-requests-catchup, decision-request), so the organization
// credential stays inside the CLI. Harklight calls go through
// `tightbeam harklight-agent`, the Agent this Tightbeam ships.
//
// Each request goes out as a Harklight request whose choices are the
// request's exact options. When Harklight reports that the owner (a person,
// not an agent) tapped one of them, the relay records that exact choice as
// the ruling, as the program decision-request-relay, and reports the outcome
// back to Harklight. It never reads typed text and writes nothing else to
// Tightbeam; the message also gives the exact command to answer with.
//
// Notices, catch-up rows and Harklight feed lines are hints. Only an exact
// owner-scoped read of a request may cause a send or a closure, and only an
// exact read of the sent message may cause a ruling; an unreadable request
// is unknown, never closed.
//
// When the installation moves the relay to another Harklight connection, the
// gateway also runs it for the old one with `--moved-to <state dir>` of the
// relay on the new one. That run sends nothing. It takes each message down
// once the new connection has sent the request, records a tap made on the old
// message before then, and exits when nothing of its own is left.
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::fs::OpenOptions;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender, TrySendError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const RAISER: &str = "process:tightbeam/coordinator-hold";
pub const SENDER: &str = "app:tightbeam/decision-request-relay";
/// The program name a ruling is recorded under; Tightbeam allowlists it when
/// the bundled relay is enabled.
pub const PROCESS: &str = "decision-request-relay";
const RETRY_LABEL: &str = "Capacity is restored, retry now";
const RUN_TIMEOUT: Duration = Duration::from_secs(45);
const READY_TIMEOUT: Duration = Duration::from_secs(120);
const CATCHUP_PAGES: usize = 100;
const WATCH_BUFFER: usize = 2048;
// Phases that end a request's work. Nothing retries from them.
const SETTLED: &[&str] = &["closed", "refused", "blocked", "retract-refused", "ignored"];
const STATUSES: &[&str] = &[
    "open",
    "answered",
    "ruled",
    "withdrawn",
    "superseded",
    "consumed",
    "returned",
];

type Record = Map<String, Value>;

/// UUIDv4 wire format with deterministic digest bits, so lost relay or Agent
/// state cannot produce a second operation or conversation for a request.
pub fn stable_id(request_id: &str, purpose: &str) -> String {
    let digest =
        Sha256::digest(format!("organization-decision-relay/v1/{purpose}/{request_id}").as_bytes());
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

fn now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs_f64())
        .unwrap_or(0.0)
}

fn shell_quote(value: &str) -> String {
    let safe = !value.is_empty()
        && value
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || "@%+=:,./_-".contains(ch));
    if safe {
        value.to_owned()
    } else {
        format!("'{}'", value.replace('\'', "'\"'\"'"))
    }
}

fn save(path: &Path, value: &Value) -> Result<(), String> {
    let parent = path.parent().ok_or("state path has no directory")?;
    std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    let temp = path.with_extension("tmp");
    let mut file = std::fs::File::create(&temp).map_err(|error| error.to_string())?;
    let text = serde_json::to_string_pretty(value).map_err(|error| error.to_string())?;
    file.write_all(text.as_bytes())
        .and_then(|_| file.sync_all())
        .map_err(|error| error.to_string())?;
    std::fs::rename(&temp, path).map_err(|error| error.to_string())?;
    std::fs::File::open(parent)
        .and_then(|dir| dir.sync_all())
        .map_err(|error| error.to_string())
}

/// Runs a command and parses its stdout as JSON (anything else is `{}`).
/// Command error output is never copied into state or logs.
fn run(args: &[String], cwd: &Path) -> Result<(i32, Value), String> {
    run_reading_refusal(args, cwd).map(|(code, value, _)| (code, value))
}

/// As `run`, and also returns the Tightbeam CLI's machine-readable refusal
/// line (a JSON object with `"ok":false`), reduced to its HTTP status and
/// error code.
fn run_reading_refusal(args: &[String], cwd: &Path) -> Result<(i32, Value, Value), String> {
    let mut child = Command::new(&args[0])
        .args(&args[1..])
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("could not run {}: {error}", args[0]))?;
    let mut stdout = child.stdout.take().expect("piped");
    let mut stderr = child.stderr.take().expect("piped");
    let reader = std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stdout.read_to_string(&mut text);
        text
    });
    let errors = std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stderr.read_to_string(&mut text);
        text
    });
    let deadline = Instant::now() + RUN_TIMEOUT;
    let status = loop {
        match child.try_wait().map_err(|error| error.to_string())? {
            Some(status) => break status,
            None if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!(
                    "{} timed out",
                    args.get(1).map_or("", String::as_str)
                ));
            }
            None => std::thread::sleep(Duration::from_millis(20)),
        }
    };
    let text = reader.join().unwrap_or_default();
    let errors = errors.join().unwrap_or_default();
    let value = serde_json::from_str(&text).unwrap_or_else(|_| json!({}));
    let refusal = text
        .lines()
        .chain(errors.lines())
        .filter(|line| line.starts_with('{'))
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter(|line| line.get("ok") == Some(&Value::Bool(false)))
        .last()
        .map(|line| {
            json!({
                "httpStatus": field(&line, "httpStatus"),
                "code": field(field(&line, "error"), "code"),
            })
        })
        .unwrap_or(Value::Null);
    Ok((status.code().unwrap_or(-1), value, refusal))
}

fn field<'a>(value: &'a Value, key: &str) -> &'a Value {
    value.get(key).unwrap_or(&Value::Null)
}

fn text<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str)
}

fn phase(record: &Record) -> &str {
    record.get("phase").and_then(Value::as_str).unwrap_or("")
}

/// The message here may have been taken down while the request stayed open, so
/// only reading it says whether the request still has one on this connection.
/// Saved before a handover touches the message: a relay stopped at any point
/// of one finds out where it got to.
fn unsure(record: &Record) -> bool {
    record.get("unsure").and_then(Value::as_bool) == Some(true)
}

/// How often the request has come back to this connection.
fn moves(record: &Record) -> i64 {
    record.get("moves").and_then(Value::as_i64).unwrap_or(0)
}

fn set_phase(record: &mut Record, phase: &str) {
    record.insert("phase".into(), json!(phase));
}

fn labels(row: &Value) -> Vec<String> {
    field(row, "options")
        .as_array()
        .map(|options| {
            options
                .iter()
                .filter_map(|option| text(option, "label").map(str::to_owned))
                .collect()
        })
        .unwrap_or_default()
}

/// An exact read of `request_id` that says which request it is and where it
/// stands. Enough to tell a coordinator hold from any other request.
fn readable_row(row: &Value, request_id: &str) -> bool {
    text(row, "id") == Some(request_id)
        && text(row, "kind").is_some()
        && text(row, "raiserId").is_some()
        && text(row, "status").is_some()
        && field(row, "rowVersion")
            .as_i64()
            .is_some_and(|version| version > 0)
}

/// One of the coordinator-hold requests this relay carries.
fn hold_row(row: &Value) -> bool {
    text(row, "kind") == Some("operator") && text(row, "raiserId") == Some(RAISER)
}

/// A hold request complete enough to send or close.
fn complete_hold(row: &Value) -> bool {
    let options_ok = field(row, "options").as_array().is_some_and(|options| {
        options
            .iter()
            .all(|option| option.is_object() && text(option, "label").is_some())
    });
    text(row, "status").is_some_and(|status| STATUSES.contains(&status))
        && text(row, "question").is_some()
        && options_ok
}

/// Work on a taken-up answer that has not finished: the ruling, its report
/// to Harklight, or a message read that failed.
fn answer_outstanding(record: &Record) -> bool {
    let answer = record.get("answer");
    let state = answer.and_then(|answer| text(answer, "state"));
    let reported = answer
        .and_then(|answer| answer.get("reported"))
        .and_then(Value::as_bool);
    state == Some("pending")
        || (matches!(state, Some("applied" | "refused")) && reported != Some(true))
        || (answer.is_none() && record.get("answer_check").and_then(Value::as_bool) == Some(true))
}

/// The Harklight choice id (and value) of a request's option at `index`.
fn choice_id(rid: &str, index: usize) -> String {
    stable_id(rid, &format!("choice/{index}"))
}

/// A Harklight time in milliseconds as a UTC time.
fn utc(ms: i64) -> Option<String> {
    chrono::DateTime::from_timestamp_millis(ms)
        .map(|time| time.to_rfc3339_opts(chrono::SecondsFormat::Millis, true))
}

/// What a scoped lookup of already-sent messages found.
#[derive(PartialEq)]
enum Found {
    Sent,
    Absent,
    Unknown,
}

pub struct Relay {
    owner: String,
    cli: PathBuf,
    root: PathBuf,
    path: PathBuf,
    state: Value,
    // The connection this state belongs to; none for the default one.
    connection: Option<String>,
    // The state directory of the relay that carries these requests now.
    moved_to: Option<PathBuf>,
}

impl Relay {
    fn new(options: Options, cli: PathBuf, root: PathBuf) -> Result<Self, String> {
        std::fs::create_dir_all(&root).map_err(|error| error.to_string())?;
        let path = root.join("relay.json");
        let mut relay = Relay {
            owner: options.owner,
            cli,
            root,
            path,
            state: json!({}),
            connection: options.connection,
            moved_to: options.moved_to,
        };
        relay.load()?;
        Ok(relay)
    }

    fn load(&mut self) -> Result<(), String> {
        self.state = match std::fs::read_to_string(&self.path) {
            Ok(text) => serde_json::from_str(&text).map_err(|error| error.to_string())?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => json!({"requests": {}}),
            Err(error) => return Err(error.to_string()),
        };
        Ok(())
    }

    fn persist(&self) -> Result<(), String> {
        save(&self.path, &self.state)
    }

    fn requests(&mut self) -> &mut Map<String, Value> {
        self.state
            .as_object_mut()
            .expect("state is an object")
            .entry("requests")
            .or_insert_with(|| json!({}))
            .as_object_mut()
            .expect("requests is an object")
    }

    fn record(&mut self, rid: &str) -> Option<Record> {
        self.requests().get(rid).and_then(Value::as_object).cloned()
    }

    /// Stores a request's record and saves the whole state.
    fn put(&mut self, rid: &str, record: &Record) -> Result<(), String> {
        self.requests()
            .insert(rid.to_owned(), Value::Object(record.clone()));
        self.persist()
    }

    fn source_versions(&mut self) -> &mut Map<String, Value> {
        self.state
            .as_object_mut()
            .expect("state is an object")
            .entry("sourceVersions")
            .or_insert_with(|| json!({}))
            .as_object_mut()
            .expect("sourceVersions is an object")
    }

    fn report(&self, rid: &str, phase: &str) {
        eprintln!("{}", json!({"request_id": rid, "phase": phase}));
    }

    fn tightbeam(&self, args: &[&str]) -> Result<(i32, Value), String> {
        let mut argv = vec![self.cli.to_string_lossy().into_owned()];
        argv.extend(args.iter().map(|arg| (*arg).to_owned()));
        argv.extend(["--as-user".to_owned(), self.owner.clone()]);
        run(&argv, &self.root)
    }

    fn agent(&self, args: &[String]) -> Result<(i32, Value), String> {
        let mut argv = vec![
            self.cli.to_string_lossy().into_owned(),
            "harklight-agent".to_owned(),
            "--state-dir".to_owned(),
            self.root.join("agent").to_string_lossy().into_owned(),
        ];
        argv.extend(args.iter().cloned());
        run(&argv, &self.root)
    }

    fn agent_str(&self, args: &[&str]) -> Result<(i32, Value), String> {
        let args: Vec<String> = args.iter().map(|arg| (*arg).to_owned()).collect();
        self.agent(&args)
    }

    fn detail(&self, rid: &str) -> Result<Option<Value>, String> {
        let (code, data) = self.tightbeam(&["decision-request", "--request", rid])?;
        let row = field(&data, "decisionRequest");
        if code != 0 || !readable_row(row, rid) {
            self.report(rid, "exact-detail-unknown");
            return Ok(None);
        }
        Ok(Some(row.clone()))
    }

    fn accept(
        &mut self,
        rid: &str,
        record: &mut Record,
        code: i32,
        data: &Value,
    ) -> Result<bool, String> {
        if code == 2 {
            let conflict = text(data, "error") == Some("idempotency_conflict")
                && field(data, "status").as_i64() == Some(409);
            set_phase(record, if conflict { "lookup" } else { "refused" });
            let refusal: Map<String, Value> = ["kind", "status", "error", "op_id", "request_id"]
                .iter()
                .map(|key| ((*key).to_owned(), field(data, key).clone()))
                .collect();
            record.insert("refusal".into(), Value::Object(refusal));
            self.put(rid, record)?;
            if conflict {
                self.find_sent(rid, record, true)?;
            } else {
                self.report(rid, "definite-refusal; manual correction required");
            }
            return Ok(phase(record) == "sent");
        }
        if data.get("op_id") != record.get("op_id") {
            self.report(rid, "unconfirmed-operation");
            return Ok(false);
        }
        if code == 0 && text(data, "kind") == Some("committed") {
            if let Some(item) = text(data, "item_id") {
                set_phase(record, "sent");
                record.insert("item_id".into(), json!(item));
                record.insert("session".into(), field(data, "session_handle").clone());
                self.put(rid, record)?;
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// The stable id of one of a request's Harklight operations or of its
    /// conversation. It differs for each connection and each time the request
    /// comes back to one, so a new message is never taken for an old one.
    fn id(&self, rid: &str, record: &Record, purpose: &str) -> String {
        let mut purpose = purpose.to_owned();
        if let Some(connection) = &self.connection {
            purpose.push_str(&format!("/connection/{connection}"));
        }
        let moves = moves(record);
        if moves > 0 {
            purpose.push_str(&format!("/move/{moves}"));
        }
        stable_id(rid, &purpose)
    }

    /// Whether the new connection has a live message for this request.
    fn sent_on_new_connection(&self, rid: &str) -> bool {
        let Some(root) = &self.moved_to else {
            return false;
        };
        std::fs::read_to_string(root.join("relay.json"))
            .ok()
            .and_then(|state| serde_json::from_str::<Value>(&state).ok())
            .and_then(|state| field(field(&state, "requests"), rid).as_object().cloned())
            .is_some_and(|record| phase(&record) == "sent" && !unsure(&record))
    }

    /// Nothing is left to do on a connection the relay has moved from.
    fn left(&mut self) -> bool {
        self.moved_to.is_some()
            && self
                .requests()
                .values()
                .filter_map(Value::as_object)
                .all(|record| SETTLED.contains(&phase(record)) && !answer_outstanding(record))
    }

    fn op_id(record: &Record) -> String {
        record
            .get("op_id")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned()
    }

    fn recover(&mut self, rid: &str, record: &mut Record) -> Result<&'static str, String> {
        let op = Self::op_id(record);
        let journal = text(&self.state, "journal_id")
            .unwrap_or_default()
            .to_owned();
        let (code, data) = self.agent_str(&["retry", "--op-id", &op, "--journal-id", &journal])?;
        if self.accept(rid, record, code, &data)? {
            return Ok("sent");
        }
        match phase(record) {
            "refused" => return Ok("refused"),
            "lookup" => return Ok("lookup"),
            _ => {}
        }
        if code == 1
            && text(&data, "kind") == Some("operation_absent")
            && text(&data, "op_id") == Some(op.as_str())
        {
            return Ok("absent");
        }
        self.report(rid, "send-unresolved; retained same operation id");
        Ok("unknown")
    }

    /// The message: what it is, that tapping a choice answers it, and the
    /// exact command that answers it in Tightbeam.
    fn message(&self, rid: &str, question: &str, options: &[String]) -> String {
        let retry = options.iter().any(|option| option == RETRY_LABEL).then(|| {
            [
                "tightbeam",
                "operator-rule",
                rid,
                "--decision",
                RETRY_LABEL,
                "--as-user",
                &self.owner,
            ]
            .iter()
            .map(|arg| shell_quote(arg))
            .collect::<Vec<_>>()
            .join(" ")
        });
        let instructions = format!(
            "Waiting needs no action: this request stays open if unanswered, and Tightbeam resumes \
             work as capacity returns.\nTo decide here, tap one of the choices. When Harklight reports \
             that you made the tap (Harklight Server 0.2.54 or later), the relay records that \
             choice as your ruling, attributed to the program {PROCESS}, and Harklight shows it \
             as applied. Typed replies do not record a Tightbeam answer. If the request is still \
             open after you tap, your tap was not recorded and nothing changed.\n{}",
            match retry {
                Some(command) => format!(
                    "Only if capacity is restored and you want to retry now, you can also run \
                     this exact command in Tightbeam:\n{command}"
                ),
                None => "No retry choice is currently available.".to_owned(),
            }
        );
        format!(
            "This is Tightbeam's own decision request, passed on by Tightbeam's decision-request \
             relay. No agent or model is involved.\n\n{question}\n\n{instructions}\n\nExact \
             Tightbeam options:\n{}\n\nTightbeam request ID: {rid}\n",
            options.join("\n")
        )
    }

    fn content_matches(record: &Record, question: &Value, options: &[String]) -> bool {
        record.get("question") == Some(question) && record.get("options") == Some(&json!(options))
    }

    fn send(&mut self, rid: &str, row: &Value, record: &mut Record) -> Result<(), String> {
        let options = labels(row);
        let question = field(row, "question");
        if record.get("question").is_some_and(|saved| !saved.is_null())
            && !Self::content_matches(record, question, &options)
        {
            set_phase(record, "blocked");
            self.put(rid, record)?;
            self.report(rid, "saved-content-changed; manual resolution required");
            return Ok(());
        }
        match phase(record) {
            "refused" => {
                self.report(rid, "definite-refusal; manual correction required");
                return Ok(());
            }
            "lookup" => {
                self.find_sent(rid, record, true)?;
                return Ok(());
            }
            "recover" => {
                if self.find_sent(rid, record, false)? != Found::Absent {
                    return Ok(());
                }
            }
            _ => {}
        }
        if matches!(phase(record), "recover" | "submitting") {
            if self.recover(rid, record)? != "absent" {
                return Ok(());
            }
            // Absence proven in the original journal; never prepare after unknown.
            set_phase(record, "new");
        }
        if phase(record) == "new" {
            let question = question.as_str().ok_or("invalid decision question")?;
            let body = self.message(rid, question, &options);
            let args: Vec<String> = vec![
                "send".to_owned(),
                "--prepare".to_owned(),
                "--op-id".to_owned(),
                Self::op_id(record),
                "--session".to_owned(),
                self.id(rid, record, "session"),
                "--sender-id".to_owned(),
                SENDER.to_owned(),
                "--display-name".to_owned(),
                "Tightbeam".to_owned(),
                "--title".to_owned(),
                "Tightbeam is waiting for your decision".to_owned(),
                "--body".to_owned(),
                body,
                "--importance".to_owned(),
                "high".to_owned(),
                "--kind".to_owned(),
                "blocker".to_owned(),
                "--type".to_owned(),
                "request".to_owned(),
            ];
            // The request's exact options are its choices, in order. Each
            // choice's value is an id derived from the request, never its
            // label: Harklight matches a written answer equal to a choice's
            // value as that choice, so a typed label stays typed text.
            let choices: Vec<Value> = options
                .iter()
                .enumerate()
                .map(|(index, label)| json!({"id": choice_id(rid, index), "label": label}))
                .collect();
            let path = self.root.join("choices").join(format!("{rid}.json"));
            save(&path, &json!(choices))?;
            let mut args = args;
            args.extend([
                "--choices-json".to_owned(),
                path.to_string_lossy().into_owned(),
            ]);
            // Freeze exact inputs before contacting Harklight.
            record.insert("args".into(), json!(args));
            record.insert("question".into(), json!(question));
            record.insert("options".into(), json!(options));
            set_phase(record, "preparing");
            self.put(rid, record)?;
        }
        if phase(record) == "preparing" {
            let args: Vec<String> = record
                .get("args")
                .and_then(Value::as_array)
                .map(|args| {
                    args.iter()
                        .filter_map(Value::as_str)
                        .map(str::to_owned)
                        .collect()
                })
                .unwrap_or_default();
            let (code, data) = self.agent(&args)?;
            if self.accept(rid, record, code, &data)? {
                return Ok(());
            }
            if code != 0
                || text(&data, "kind") != Some("prepared")
                || text(&data, "op_id") != Some(Self::op_id(record).as_str())
            {
                self.report(rid, "preparation-unconfirmed");
                return Ok(());
            }
            set_phase(record, "prepared");
            record.insert("prepared".into(), data);
            self.put(rid, record)?;
        }
        if phase(record) == "prepared" {
            let Some(current) = self.detail(rid)? else {
                return Ok(());
            };
            // This read stands alone: hold it to the same checks before use.
            if !hold_row(&current) || !complete_hold(&current) {
                self.report(rid, "exact-detail-unknown");
                return Ok(());
            }
            if text(&current, "status") != Some("open") {
                set_phase(record, "closed");
                self.put(rid, record)?;
                return Ok(());
            }
            if !Self::content_matches(record, field(&current, "question"), &labels(&current)) {
                set_phase(record, "blocked");
                self.put(rid, record)?;
                self.report(rid, "decision-request-changed-before-send");
                return Ok(());
            }
            // Durable intent precedes the only submit. Crashes resume via retry.
            set_phase(record, "submitting");
            self.put(rid, record)?;
            let op = Self::op_id(record);
            let (code, data) = self.agent_str(&["send", "--execute", "--op-id", &op])?;
            if !self.accept(rid, record, code, &data)? {
                self.report(rid, "submission-unconfirmed");
            }
        }
        Ok(())
    }

    /// Read-only, scoped server lookup; works with a fresh Agent journal.
    /// Matches the sender AND an exact request-id line, never the title.
    fn find_sent(
        &mut self,
        rid: &str,
        record: &mut Record,
        conflict: bool,
    ) -> Result<Found, String> {
        let session = self.id(rid, record, "session");
        let marker = format!("Tightbeam request ID: {rid}");
        let mut page: Option<String> = None;
        let mut found: Vec<Value> = Vec::new();
        let mut seen = std::collections::HashSet::new();
        loop {
            let mut args = vec![
                "messages".to_owned(),
                "--session".to_owned(),
                session.clone(),
            ];
            if let Some(page) = &page {
                args.extend(["--page".to_owned(), page.clone()]);
            }
            let (code, data) = self.agent(&args)?;
            let Some(messages) = field(&data, "messages").as_array() else {
                self.report(rid, "message-lookup-failed");
                return Ok(Found::Unknown);
            };
            if code != 0 {
                self.report(rid, "message-lookup-failed");
                return Ok(Found::Unknown);
            }
            for message in messages {
                let body = field(field(message, "message"), "body")
                    .as_str()
                    .unwrap_or("");
                if text(message, "session") == Some(session.as_str())
                    && text(message, "sender") == Some(SENDER)
                    && body.lines().any(|line| line == marker)
                {
                    found.push(message.clone());
                }
            }
            page = text(&data, "next_page")
                .filter(|next| !next.is_empty())
                .map(str::to_owned);
            let Some(next) = &page else { break };
            if !seen.insert(next.clone()) {
                self.report(rid, "invalid-message-pagination");
                return Ok(Found::Unknown);
            }
        }
        if found.len() == 1 {
            set_phase(record, "sent");
            record.insert("item_id".into(), field(&found[0], "item_id").clone());
            record.insert("session".into(), field(&found[0], "session").clone());
            record.insert("unsure".into(), json!(true));
            self.put(rid, record)?;
            return Ok(Found::Sent);
        }
        if !found.is_empty() || conflict {
            set_phase(record, "blocked");
            self.put(rid, record)?;
            self.report(rid, "sent-message-recovery-needs-manual-resolution");
            return Ok(Found::Unknown);
        }
        Ok(Found::Absent)
    }

    fn recover_closed(&mut self, rid: &str, record: &mut Record) -> Result<(), String> {
        // Never execute a pending send after closure, even if it was prepared.
        if self.find_sent(rid, record, false)? == Found::Absent {
            set_phase(record, "closed");
            self.put(rid, record)?;
        }
        Ok(())
    }

    fn retract(&mut self, rid: &str, record: &mut Record) -> Result<(), String> {
        let item = record
            .get("item_id")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        let (code, data) = self.agent_str(&["message-get", "--item-id", &item])?;
        let message = field(&data, "message");
        if code != 0 || text(message, "item_id") != Some(item.as_str()) {
            self.report(rid, "retraction-read-failed");
            return Ok(());
        }
        let terminal = text(field(message, "terminal"), "state");
        if terminal == Some("answered") {
            // Answered before it could be taken down: the request is no
            // longer open, so a tapped choice is reported back as refused.
            self.take_answer(rid, record, message)?;
        }
        if matches!(terminal, Some("answered" | "retracted")) {
            set_phase(record, "closed");
            self.put(rid, record)?;
            return Ok(());
        }
        let op = self.id(rid, record, "retract");
        let (code, data) = self.agent_str(&["retract", "--item-id", &item, "--op-id", &op])?;
        let committed = code == 0
            && text(&data, "kind") == Some("committed")
            && text(&data, "op_id") == Some(op.as_str());
        let conflict = (code == 2 && field(&data, "status").as_i64() == Some(409))
            .then(|| text(&data, "error"))
            .flatten();
        let already = matches!(conflict, Some("already_closed" | "already_retracted"));
        if conflict == Some("already_closed") && self.moved_to.is_some() {
            // Answered since the read above, and the request may still be
            // open: the retry reads that answer.
            self.report(rid, "answered-before-retraction");
        } else if committed || already {
            set_phase(record, "closed");
            self.put(rid, record)?;
        } else if code == 2 && self.moved_to.is_some() {
            // The request is still asked here as well: keep trying.
            self.report(rid, "retraction-refused; the earlier message still asks");
        } else if code == 2 {
            set_phase(record, "retract-refused");
            let refusal: Map<String, Value> = ["kind", "status", "error", "op_id"]
                .iter()
                .map(|key| ((*key).to_owned(), field(&data, key).clone()))
                .collect();
            record.insert("refusal".into(), Value::Object(refusal));
            self.put(rid, record)?;
            self.report(rid, "retraction-refused; manual resolution required");
        } else {
            self.report(rid, "retraction-unconfirmed");
        }
        Ok(())
    }

    /// A request with no message of its own yet on this connection.
    fn unsent(&self, rid: &str, moves: i64) -> Record {
        let mut record = Record::new();
        if moves > 0 {
            record.insert("moves".into(), json!(moves));
        }
        let op = self.id(rid, &record, "send");
        record.insert("op_id".into(), json!(op));
        set_phase(&mut record, "recover");
        record
    }

    /// Hands an open request over to the new connection: its message here
    /// comes down once the new one is out. Until then a tap on this one counts.
    fn hand_over(&mut self, rid: &str, record: &mut Record) -> Result<(), String> {
        record.insert("unsure".into(), json!(true));
        self.put(rid, record)?;
        if phase(record) != "sent" {
            self.recover_closed(rid, record)?;
        }
        if phase(record) == "sent" {
            if self.sent_on_new_connection(rid) {
                self.retract(rid, record)?;
            } else {
                record.insert("answer_check".into(), json!(true));
                self.put(rid, record)?;
            }
        }
        Ok(())
    }

    /// Finds out whether an open request still has its message on this
    /// connection, and starts over with a new one if it was taken down.
    fn resume(&mut self, rid: &str, record: &mut Record) -> Result<(), String> {
        let taken_down = match phase(record) {
            "closed" => !answer_outstanding(record),
            "sent" => {
                let item = record
                    .get("item_id")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_owned();
                let (code, data) = self.agent_str(&["message-get", "--item-id", &item])?;
                let message = field(&data, "message");
                if code != 0 || text(message, "item_id") != Some(item.as_str()) {
                    self.report(rid, "message-read-failed");
                    return Ok(());
                }
                let terminal = text(field(message, "terminal"), "state");
                let taken_down = terminal == Some("retracted");
                if terminal == Some("answered") {
                    // An answer that was not recorded left the request open.
                    // If it moved away and back since, a later message asks.
                    let mut later = self.unsent(rid, moves(record) + 1);
                    match self.find_sent(rid, &mut later, false)? {
                        Found::Sent => {
                            *record = later;
                            return Ok(());
                        }
                        Found::Unknown => return Ok(()),
                        Found::Absent => {}
                    }
                }
                if !taken_down {
                    record.remove("unsure");
                    self.take_answer(rid, record, message)?;
                }
                taken_down
            }
            _ => {
                // Never sent, so there is no message to be unsure of.
                record.remove("unsure");
                false
            }
        };
        if taken_down {
            // Ids move on only past a message that was really sent.
            let sent = record.get("item_id").is_some_and(Value::is_string);
            *record = self.unsent(rid, moves(record) + i64::from(sent));
        }
        self.put(rid, record)
    }

    /// Tracks the hint durably before the first fallible exact read; a hint
    /// grants no authority to send or close.
    fn reconcile(&mut self, rid: &str, hinted: Option<i64>, retrying: bool) -> Result<(), String> {
        if rid.is_empty() {
            self.report("discovery", "unusable-request-id");
            return Ok(());
        }
        let mut record = match self.record(rid) {
            Some(record) => record,
            // New requests go out on the new connection only.
            None if self.moved_to.is_some() => return Ok(()),
            None => self.unsent(rid, 0),
        };
        if let Some(hinted) = hinted {
            let observed = record
                .get("observedVersion")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            record.insert("observedVersion".into(), json!(observed.max(hinted)));
        }
        self.put(rid, &record)?;
        let mut result = self.reconcile_exact(rid, hinted, retrying);
        if result.is_ok()
            && self
                .record(rid)
                .is_some_and(|record| answer_outstanding(&record))
        {
            result = self.check_answer(rid);
        }
        self.schedule(rid)?;
        result
    }

    /// Schedules only retained transient work. Preserves the deadline across
    /// duplicate events; attempts increment only when due.
    fn schedule(&mut self, rid: &str) -> Result<(), String> {
        let Some(mut record) = self.record(rid) else {
            return Ok(());
        };
        // Back on this connection, only an exact read says whether a request
        // handed over from it still needs a message here.
        let settled =
            SETTLED.contains(&phase(&record)) && (self.moved_to.is_some() || !unsure(&record));
        let pending = phase(&record) != "sent"
            || self.moved_to.is_some()
            || unsure(&record)
            || record.get("close_pending").and_then(Value::as_bool) == Some(true);
        if (settled || !pending) && !answer_outstanding(&record) {
            record.remove("retry");
        } else if !record.contains_key("retry") {
            record.insert("retry".into(), json!({"attempts": 0, "at": now() + 5.0}));
        }
        self.put(rid, &record)
    }

    /// The request's listener has ended: read its message on a retry, backing
    /// off while listeners keep ending, and start a listener again after.
    fn listener_ended(&mut self, rid: &str) -> Result<(), String> {
        let Some(mut record) = self.record(rid) else {
            return Ok(());
        };
        let ends = record
            .get("listener_ends")
            .and_then(Value::as_i64)
            .unwrap_or(0)
            + 1;
        let backoff = (5.0 * 2f64.powi(ends.min(6) as i32)).min(300.0);
        record.insert("listener_ends".into(), json!(ends));
        record.insert("answer_check".into(), json!(true));
        record.insert(
            "retry".into(),
            json!({"attempts": ends, "at": now() + backoff}),
        );
        self.put(rid, &record)?;
        self.report(
            rid,
            "harklight-listener-ended; the message is read on retry",
        );
        Ok(())
    }

    /// A line from a running listener: it is working again.
    fn listener_heard(&mut self, rid: &str) -> Result<(), String> {
        let Some(mut record) = self.record(rid) else {
            return Ok(());
        };
        if record.remove("listener_ends").is_some() {
            self.put(rid, &record)?;
        }
        Ok(())
    }

    /// A Harklight feed line for a sent request's conversation: read the
    /// message and take up its answer, if any.
    fn answer_hint(&mut self, rid: &str) -> Result<(), String> {
        self.check_answer(rid)?;
        self.schedule(rid)
    }

    /// Reads the sent message exactly and takes up its answer, or carries on
    /// with an answer already taken up.
    fn check_answer(&mut self, rid: &str) -> Result<(), String> {
        let Some(mut record) = self.record(rid) else {
            return Ok(());
        };
        if record.contains_key("answer") {
            return self.settle_answer(rid, &mut record);
        }
        let Some(item) = record
            .get("item_id")
            .and_then(Value::as_str)
            .map(str::to_owned)
        else {
            return Ok(());
        };
        let (code, data) = self.agent_str(&["message-get", "--item-id", &item])?;
        let message = field(&data, "message");
        if code != 0 || text(message, "item_id") != Some(item.as_str()) {
            record.insert("answer_check".into(), json!(true));
            self.put(rid, &record)?;
            self.report(rid, "answer-read-failed");
            return Ok(());
        }
        record.remove("answer_check");
        self.take_answer(rid, &mut record, message)
    }

    /// Takes up a sent message's answer once. Only an exact choice that
    /// Harklight says a person entered becomes a ruling; any other answer,
    /// including typed text, leaves the request to the command.
    fn take_answer(
        &mut self,
        rid: &str,
        record: &mut Record,
        message: &Value,
    ) -> Result<(), String> {
        let terminal = field(message, "terminal");
        if record.contains_key("answer") || text(terminal, "state") != Some("answered") {
            return self.put(rid, record);
        }
        let outcome = field(terminal, "outcome");
        let label = (text(outcome, "kind") == Some("choice"))
            .then(|| text(outcome, "label"))
            .flatten();
        // The options this request was sent with; after lost relay state, the
        // request's own options from an exact read.
        let options: Vec<String> = match record.get("options").and_then(Value::as_array) {
            Some(saved) => saved
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect(),
            None => match self.detail(rid)? {
                Some(row) if hold_row(&row) && complete_hold(&row) => labels(&row),
                _ => {
                    record.insert("answer_check".into(), json!(true));
                    return self.put(rid, record);
                }
            },
        };
        let id = text(outcome, "id");
        let exact = label.filter(|label| {
            options.iter().enumerate().any(|(index, option)| {
                option == label && id == Some(choice_id(rid, index).as_str())
            })
        });
        let author = match text(terminal, "answer_author") {
            Some(author @ ("person" | "agent" | "unknown")) => author,
            Some(_) => "other",
            None => "missing",
        };
        // Harklight Server 0.2.56 and later say whether the answer was a tapped
        // choice or written text. Where the Server does not say, the hidden
        // choice id above is what tells a tap from visible text.
        let input = match terminal.get("answer_input").map(Value::as_str) {
            None => "missing",
            Some(Some(input @ ("selection" | "written"))) => input,
            Some(_) => "other",
        };
        let revision = field(message, "revision").as_i64();
        let at = field(terminal, "at_ms").as_i64().and_then(utc);
        let item = text(message, "item_id");
        let answer = match (author, input, exact, revision, at, item) {
            (
                "person",
                "selection" | "missing",
                Some(label),
                Some(revision),
                Some(at),
                Some(item),
            ) => json!({
                "state": "pending",
                "label": label,
                "item": item,
                "revision": revision,
                "answeredAt": at,
            }),
            _ => {
                let reason = if author != "person" {
                    format!("answer-author-{author}")
                } else if !matches!(input, "selection" | "missing") {
                    format!("answer-input-{input}")
                } else if exact.is_none() {
                    "answer-not-an-exact-choice".to_owned()
                } else {
                    "answer-incomplete".to_owned()
                };
                self.report(
                    rid,
                    &format!("{reason}; not recorded, the command still applies"),
                );
                json!({"state": "ignored", "reason": reason})
            }
        };
        record.insert("answer".into(), answer);
        self.put(rid, record)?;
        self.settle_answer(rid, record)
    }

    /// Records a taken-up choice as the ruling, then reports the outcome to
    /// Harklight. Both steps repeat safely: Tightbeam replays an identical
    /// relay ruling, and the report reuses its operation id.
    fn settle_answer(&mut self, rid: &str, record: &mut Record) -> Result<(), String> {
        let mut answer = record
            .get("answer")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        let get = |key: &str| {
            answer
                .get(key)
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned()
        };
        let item = get("item");
        if get("state") == "pending" {
            let revision = answer
                .get("revision")
                .and_then(Value::as_i64)
                .unwrap_or_default();
            let args: Vec<String> = [
                self.cli.to_string_lossy().as_ref(),
                "operator-rule",
                rid,
                "--decision",
                &get("label"),
                "--as-process",
                PROCESS,
                "--harklight-message",
                &item,
                "--harklight-revision",
                &revision.to_string(),
                "--harklight-answered-at",
                &get("answeredAt"),
            ]
            .iter()
            .map(|arg| (*arg).to_owned())
            .collect();
            let (code, _, refusal) = run_reading_refusal(&args, &self.root)?;
            let definite = field(&refusal, "httpStatus")
                .as_i64()
                .is_some_and(|status| (400..500).contains(&status))
                && field(&refusal, "code").is_string();
            if code == 0 {
                answer.insert("state".into(), json!("applied"));
            } else if definite {
                // Already ruled or withdrawn, or not accepted from this
                // program: nothing changed in Tightbeam.
                answer.insert("state".into(), json!("refused"));
                answer.insert("refusal".into(), field(&refusal, "code").clone());
                self.report(rid, "ruling-refused; the request is unchanged");
            } else {
                self.report(rid, "ruling-unconfirmed");
                return Ok(());
            }
            record.insert("answer".into(), Value::Object(answer.clone()));
            self.put(rid, record)?;
        }
        let state = answer
            .get("state")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        if matches!(state.as_str(), "applied" | "refused")
            && answer.get("reported").and_then(Value::as_bool) != Some(true)
        {
            let op = self.id(rid, record, "result");
            let (code, data) = self.agent_str(&[
                "result",
                "--item-id",
                &item,
                "--status",
                &state,
                "--op-id",
                &op,
            ])?;
            let committed = code == 0
                && text(&data, "kind") == Some("committed")
                && text(&data, "op_id") == Some(op.as_str());
            let refused = code == 2
                && field(&data, "status")
                    .as_i64()
                    .is_some_and(|status| (400..500).contains(&status));
            if committed || refused {
                answer.insert("reported".into(), json!(true));
                record.insert("answer".into(), Value::Object(answer));
                self.put(rid, record)?;
                if refused {
                    self.report(rid, "answer-result-refused");
                }
            } else {
                self.report(rid, "answer-result-unconfirmed");
            }
        }
        Ok(())
    }

    fn reconcile_exact(
        &mut self,
        rid: &str,
        hinted: Option<i64>,
        retrying: bool,
    ) -> Result<(), String> {
        let Some(row) = self.detail(rid)? else {
            return Ok(());
        };
        let mut record = self.record(rid).ok_or("request record missing")?;
        if !hold_row(&row) {
            // An owner-scoped request of another kind or raiser is out of
            // scope, whatever its shape: never a closure inference or
            // permission to send.
            set_phase(&mut record, "ignored");
            return self.put(rid, &record);
        }
        if !complete_hold(&row) {
            self.report(rid, "exact-detail-unknown");
            return Ok(());
        }
        let version = field(&row, "rowVersion").as_i64().expect("validated");
        let hinted = record
            .get("observedVersion")
            .and_then(Value::as_i64)
            .or(hinted);
        let prior = self.source_versions().get(rid).and_then(Value::as_i64);
        if hinted.is_some_and(|hinted| version < hinted) {
            self.report(rid, "detail-behind-notice; rebuild-required");
            return Err("detail is behind notice".into());
        }
        if prior.is_some_and(|prior| version < prior) {
            self.report(rid, "detail-version-regressed");
            return Ok(());
        }
        let open = text(&row, "status") == Some("open");
        if unsure(&record) && self.moved_to.is_none() {
            if open {
                self.resume(rid, &mut record)?;
                if unsure(&record) {
                    return Ok(());
                }
            } else {
                record.remove("unsure");
                self.put(rid, &record)?;
            }
        }
        if SETTLED.contains(&phase(&record)) {
            return Ok(());
        }
        let close_pending = record.get("close_pending").and_then(Value::as_bool) == Some(true);
        if prior == Some(version)
            && phase(&record) == "sent"
            && !close_pending
            && self.moved_to.is_none()
        {
            return Ok(());
        }
        record.insert("close_pending".into(), json!(!open));
        self.put(rid, &record)?;
        if open {
            let deferred = record
                .get("retry")
                .and_then(|retry| retry.get("at"))
                .and_then(Value::as_f64)
                .is_some_and(|at| at > now());
            if !retrying && deferred {
                return Ok(());
            }
            if self.moved_to.is_some() {
                self.hand_over(rid, &mut record)?;
            } else if !matches!(phase(&record), "sent" | "closed") {
                self.send(rid, &row, &mut record)?;
                // A message found rather than sent may be one taken down
                // before this state was lost; a later one may exist.
                while phase(&record) == "sent" && unsure(&record) {
                    self.resume(rid, &mut record)?;
                    if unsure(&record) {
                        break;
                    }
                    if phase(&record) != "sent" {
                        self.send(rid, &row, &mut record)?;
                    }
                }
            }
        } else {
            if !matches!(phase(&record), "sent" | "closed" | "refused") {
                self.recover_closed(rid, &mut record)?;
            }
            if phase(&record) == "sent" {
                self.retract(rid, &mut record)?;
            }
        }
        if matches!(phase(&record), "closed" | "refused") || (phase(&record) == "sent" && open) {
            self.source_versions()
                .insert(rid.to_owned(), json!(version));
        }
        self.put(rid, &record)
    }

    fn retry_timeout(&mut self) -> Option<Duration> {
        let soonest = self
            .requests()
            .values()
            .filter_map(|record| record.get("retry")?.get("at")?.as_f64())
            .fold(None, |soonest: Option<f64>, at| {
                Some(soonest.map_or(at, |soonest| soonest.min(at)))
            })?;
        Some(Duration::from_secs_f64((soonest - now()).max(0.0)))
    }

    fn retry_due(&mut self) -> Result<(), String> {
        let at = now();
        let due: Vec<String> = self
            .requests()
            .iter()
            .filter(|(_, record)| {
                record
                    .get("retry")
                    .and_then(|retry| retry.get("at"))
                    .and_then(Value::as_f64)
                    .is_some_and(|due| due <= at)
            })
            .map(|(rid, _)| rid.clone())
            .collect();
        for rid in due {
            let Some(mut record) = self.record(&rid) else {
                continue;
            };
            let attempt = record
                .get("retry")
                .and_then(|retry| retry.get("attempts"))
                .and_then(Value::as_i64)
                .unwrap_or(0)
                + 1;
            // Persist the next deadline before external calls (also crash-safe).
            let backoff = (5.0 * 2f64.powi(attempt.min(6) as i32)).min(300.0);
            record.insert(
                "retry".into(),
                json!({"attempts": attempt, "at": at + backoff}),
            );
            self.put(&rid, &record)?;
            // The exact owner-scoped read is repeated before any retry action.
            if let Err(error) = self.reconcile(&rid, None, true) {
                self.report(&rid, &format!("pending-retry-{error}"));
            }
        }
        Ok(())
    }

    fn journal(&mut self) -> Result<(), String> {
        let (code, data) = self.agent_str(&["journal-id"])?;
        let journal = match text(&data, "journal_id") {
            Some(journal) if code == 0 => journal.to_owned(),
            _ => return Err("Agent journal unavailable".into()),
        };
        let previous = text(&self.state, "journal_id").map(str::to_owned);
        if previous.is_some_and(|previous| previous != journal) {
            for record in self.requests().values_mut() {
                if let Some(record) = record.as_object_mut() {
                    if !matches!(phase(record), "sent" | "closed" | "refused") {
                        set_phase(record, "lookup");
                    }
                }
            }
        }
        self.state["journal_id"] = json!(journal);
        self.persist()
    }

    fn catchup(&mut self) -> Result<(), String> {
        let mut cursor: Option<Value> = None;
        let mut seen = std::collections::HashSet::new();
        for _ in 0..CATCHUP_PAGES {
            let mut args = vec!["decision-requests-catchup", "--limit", "50"];
            let encoded = cursor.as_ref().map(Value::to_string);
            if let Some(encoded) = &encoded {
                args.extend(["--cursor", encoded.as_str()]);
            }
            let (code, page) = self.tightbeam(&args)?;
            let Some(rows) = field(&page, "decisionRequests").as_array().cloned() else {
                return Err("catch-up unknown; rebuild required".into());
            };
            if code != 0 {
                return Err("catch-up unknown; rebuild required".into());
            }
            // Keep every identifiable hint, even when its row is unreadable.
            for row in &rows {
                match text(row, "id").filter(|id| !id.is_empty()) {
                    Some(id) => {
                        let version = field(row, "sourceVersion").as_i64();
                        self.reconcile(id, version, false)?;
                    }
                    None => self.report(
                        "catchup",
                        "unreadable-row-without-id; manual recovery required",
                    ),
                }
            }
            // Omissions are unresolved work, never an empty result or closure.
            let omissions = match page.get("omissions") {
                None => Vec::new(),
                Some(Value::Array(omissions)) => omissions.clone(),
                Some(_) => return Err("malformed omissions; view remains unknown".into()),
            };
            for omitted in &omissions {
                match text(omitted, "requestId").filter(|id| !id.is_empty()) {
                    Some(id) => self.reconcile(id, None, false)?,
                    None => self.report("catchup", "omission-without-id; manual recovery required"),
                }
            }
            let next = page.get("nextCursor").ok_or("catch-up cursor missing")?;
            if next.is_null() {
                return Ok(());
            }
            let (Some(raised), Some(request)) =
                (field(next, "raisedAt").as_i64(), text(next, "requestId"))
            else {
                return Err("invalid keyset cursor".into());
            };
            if !seen.insert((raised, request.to_owned())) {
                return Err("catch-up cursor did not advance".into());
            }
            cursor = Some(next.clone());
        }
        Err("bounded catch-up exhausted; view unknown".into())
    }
}

/// The owner's decision lifecycle stream, and one Harklight feed listener
/// per sent request still waiting for an answer. Reader threads buffer
/// events while catch-up runs; overflow, EOF or a malformed line ends the
/// decision stream.
struct Stream {
    child: Child,
    events: Receiver<Event>,
    sender: SyncSender<Event>,
    // Each listener with the number that tells its end from a later one's.
    listeners: std::collections::HashMap<String, (u64, Child)>,
    started: u64,
}

enum Event {
    Watch(Option<Value>),
    Answer(String),
    ListenerEnded(String, u64),
}

enum Next {
    Frame(Value),
    Answer(String),
    ListenerEnded(String, u64),
    Ended,
    RetryDue,
}

/// Passes a child's error output to the gateway log with `label`. Forwarded
/// rather than inherited: a child left behind by a killed relay must not hold
/// the gateway's end open.
fn forward_errors(child: &mut Child, label: String) {
    let stderr = child.stderr.take().expect("piped");
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines() {
            match line {
                Ok(line) => eprintln!("{label}: {line}"),
                Err(error) => {
                    eprintln!("{label} errors could not be read: {error}");
                    return;
                }
            }
        }
    });
}

impl Stream {
    fn open(relay: &Relay) -> Result<Self, String> {
        let mut child = Command::new(&relay.cli)
            .args(["decision-watch", "--as-user", &relay.owner])
            .current_dir(&relay.root)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| format!("could not start decision-watch: {error}"))?;
        let stdout = child.stdout.take().expect("piped");
        // Why the watch ended goes to the gateway log with the relay's own lines.
        forward_errors(&mut child, "decision-watch".to_owned());
        let (sender, events): (SyncSender<Event>, _) = mpsc::sync_channel(WATCH_BUFFER);
        let watch = sender.clone();
        let pid = child.id();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                // An unreadable or malformed line ends the stream; its cause
                // goes to the gateway log.
                let frame = match line.map(|line| serde_json::from_str::<Value>(&line)) {
                    Ok(Ok(frame)) => Some(frame),
                    Ok(Err(error)) => {
                        eprintln!("decision-watch line is not JSON: {error}");
                        None
                    }
                    Err(error) => {
                        eprintln!("decision-watch output could not be read: {error}");
                        None
                    }
                };
                let ended = frame.is_none();
                match watch.try_send(Event::Watch(frame)) {
                    Ok(()) if !ended => continue,
                    Ok(()) => return,
                    Err(TrySendError::Full(_)) => {
                        // Overflow loses overlap: never continue with a partial view.
                        unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) };
                        break;
                    }
                    Err(TrySendError::Disconnected(_)) => return,
                }
            }
            let _ = watch.send(Event::Watch(None));
        });
        Ok(Stream {
            child,
            events,
            sender,
            listeners: std::collections::HashMap::new(),
            started: 0,
        })
    }

    /// Follows the Harklight conversation of a sent request. Each feed line
    /// is only a hint to read the message.
    fn listen(&mut self, relay: &Relay, rid: &str, session: &str) -> Result<(), String> {
        let mut command = Command::new(&relay.cli);
        // The gateway stops the relay with SIGKILL; on Linux the listener
        // stops with it rather than following the feed with no reader.
        #[cfg(target_os = "linux")]
        unsafe {
            use std::os::unix::process::CommandExt;
            command.pre_exec(|| {
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = command
            .args(["harklight-agent", "--state-dir"])
            .arg(relay.root.join("agent"))
            .args(["listen", "--follow", "--session", session])
            .current_dir(&relay.root)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| format!("could not start the Harklight listener: {error}"))?;
        let stdout = child.stdout.take().expect("piped");
        forward_errors(&mut child, format!("harklight-listen {rid}"));
        let sender = self.sender.clone();
        let request = rid.to_owned();
        self.started += 1;
        let generation = self.started;
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                if let Err(error) = line {
                    eprintln!("harklight-listen {request} output could not be read: {error}");
                    break;
                }
                // Waits for room rather than dropping the hint.
                if sender.send(Event::Answer(request.clone())).is_err() {
                    return;
                }
            }
            eprintln!("harklight-listen {request} ended");
            let _ = sender.send(Event::ListenerEnded(request, generation));
        });
        self.listeners.insert(rid.to_owned(), (generation, child));
        Ok(())
    }

    fn next(&self, timeout: Option<Duration>) -> Next {
        let event = match timeout {
            Some(timeout) => match self.events.recv_timeout(timeout) {
                Ok(event) => event,
                Err(RecvTimeoutError::Timeout) => return Next::RetryDue,
                Err(RecvTimeoutError::Disconnected) => Event::Watch(None),
            },
            None => match self.events.recv() {
                Ok(event) => event,
                // The reader threads are gone: the stream has ended.
                Err(mpsc::RecvError) => Event::Watch(None),
            },
        };
        match event {
            Event::Watch(frame) => frame.map_or(Next::Ended, Next::Frame),
            Event::Answer(rid) => Next::Answer(rid),
            Event::ListenerEnded(rid, generation) => Next::ListenerEnded(rid, generation),
        }
    }

    fn close(mut self) {
        for (_, (_, child)) in self.listeners.drain() {
            stop(child);
        }
        stop(self.child);
    }
}

fn stop(mut child: Child) {
    if matches!(child.try_wait(), Ok(None)) {
        unsafe { libc::kill(child.id() as libc::pid_t, libc::SIGTERM) };
        let deadline = Instant::now() + Duration::from_secs(5);
        while matches!(child.try_wait(), Ok(None)) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        let _ = child.kill();
    }
    let _ = child.wait();
}

/// Keeps one listener for each sent request still waiting for an answer and
/// stops the others. A new listener is followed by an exact read of its
/// message, so an answer that arrived first is not missed. A listener that
/// ended is started again once its retry has read the message.
fn listeners(relay: &mut Relay, stream: &mut Stream) -> Result<(), String> {
    let waiting: Vec<String> = relay
        .requests()
        .iter()
        .filter(|(_, record)| {
            text(record, "phase") == Some("sent")
                && text(record, "item_id").is_some()
                && record.get("answer").is_none()
                && record.get("retry").is_none()
        })
        .map(|(rid, _)| rid.clone())
        .collect();
    let done: Vec<String> = stream
        .listeners
        .keys()
        .filter(|rid| !waiting.contains(rid))
        .cloned()
        .collect();
    for rid in done {
        if let Some((_, child)) = stream.listeners.remove(&rid) {
            stop(child);
        }
    }
    for rid in waiting {
        if !stream.listeners.contains_key(&rid) {
            let Some(record) = relay.record(&rid) else {
                continue;
            };
            stream.listen(relay, &rid, &relay.id(&rid, &record, "session"))?;
            relay.answer_hint(&rid)?;
        }
    }
    Ok(())
}

/// Runs one subscription. `Ok` means a live watch ended, as when the gateway
/// closes it or asks for a fresh subscription: the caller subscribes again,
/// and the new catch-up covers anything in between.
fn session(relay: &mut Relay, stream: &mut Stream) -> Result<(), String> {
    let ready = match stream.events.recv_timeout(READY_TIMEOUT) {
        Ok(Event::Watch(Some(frame))) => frame,
        Ok(_) | Err(RecvTimeoutError::Disconnected) => {
            return Err("subscription not ready; no catch-up performed".into());
        }
        Err(RecvTimeoutError::Timeout) => {
            return Err("watch readiness timed out; rebuild subscription".into());
        }
    };
    if text(&ready, "type") != Some("subscription_ready")
        || text(&ready, "subscriptionId") != Some("decision-watch")
    {
        return Err("subscription not ready; no catch-up performed".into());
    }
    relay.journal()?;
    relay.catchup()?;
    // Including tracked IDs absent from catch-up: exact-read before any closure.
    let tracked: Vec<String> = relay.requests().keys().cloned().collect();
    for rid in tracked {
        relay.reconcile(&rid, None, false)?;
    }
    let mut seq = 0_i64;
    loop {
        // Timers exist only while a durable transient operation is outstanding.
        relay.retry_due()?;
        if relay.left() {
            return Ok(());
        }
        listeners(relay, stream)?;
        let frame = match stream.next(relay.retry_timeout()) {
            Next::RetryDue => continue,
            Next::Ended => return Ok(()),
            Next::Answer(rid) => {
                relay.listener_heard(&rid)?;
                relay.answer_hint(&rid)?;
                continue;
            }
            Next::ListenerEnded(rid, generation) => {
                // Only the current listener's end counts; a stopped one's
                // end arrives after it was replaced or no longer wanted.
                if stream.listeners.get(&rid).map(|(current, _)| *current) == Some(generation) {
                    if let Some((_, child)) = stream.listeners.remove(&rid) {
                        stop(child);
                    }
                    relay.listener_ended(&rid)?;
                }
                continue;
            }
            Next::Frame(frame) => frame,
        };
        let change = text(&frame, "type") == Some("change")
            && text(&frame, "class") == Some("decision_request.changed")
            && field(&frame, "schemaVersion").as_i64() == Some(2)
            && text(&frame, "subscriptionId") == Some("decision-watch");
        if change {
            if field(&frame, "seq").as_i64() != Some(seq + 1) {
                return Err("watch sequence gap; rebuild required".into());
            }
            seq += 1;
            let rid = text(field(&frame, "refs"), "decisionRequestId");
            let version = field(field(&frame, "payload"), "sourceVersion");
            let (Some(rid), Some(version)) = (rid, version.as_i64()) else {
                return Err("invalid decision notice; rebuild required".into());
            };
            relay.reconcile(rid, Some(version), false)?;
        } else if text(&frame, "type") == Some("reload_required") {
            return Ok(());
        } else if text(&frame, "type") != Some("heartbeat") {
            return Err("unknown watch envelope; verify contract before continuing".into());
        }
    }
}

struct Options {
    owner: String,
    state: PathBuf,
    connection: Option<String>,
    moved_to: Option<PathBuf>,
}

fn parse(args: &[String]) -> Result<Options, String> {
    let usage = "usage: tightbeam decision-relay --as-user <userId> --state-dir <dir> \
                 [--connection <key>] [--moved-to <dir>]";
    let mut owner = None;
    let mut state = None;
    let mut connection = None;
    let mut moved_to = None;
    let mut rest = args.iter();
    while let Some(flag) = rest.next() {
        let value = rest.next().ok_or(usage)?;
        match flag.as_str() {
            "--as-user" if owner.is_none() => owner = Some(value.clone()),
            "--state-dir" if state.is_none() => state = Some(PathBuf::from(value)),
            "--connection" if connection.is_none() => connection = Some(value.clone()),
            "--moved-to" if moved_to.is_none() => moved_to = Some(PathBuf::from(value)),
            _ => return Err(usage.into()),
        }
    }
    match (owner, state) {
        (Some(owner), Some(state)) if !owner.is_empty() => Ok(Options {
            owner,
            state,
            connection,
            moved_to,
        }),
        _ => Err(usage.into()),
    }
}

fn close_inherited_on_exec() -> Result<(), String> {
    let unlisted = |error: std::io::Error| format!("cannot list open descriptors: {error}");
    let mut fds = Vec::new();
    for entry in std::fs::read_dir("/dev/fd").map_err(unlisted)? {
        let name = entry.map_err(unlisted)?.file_name();
        let name = name.to_string_lossy();
        match name.parse::<i32>() {
            Ok(fd) => fds.push(fd),
            Err(error) => return Err(format!("unexpected descriptor name {name}: {error}")),
        }
    }
    for fd in fds.into_iter().filter(|fd| *fd > 2) {
        unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
    }
    Ok(())
}

/// Subscribes again, with a fresh catch-up, each time a live watch ends.
/// Returns only when a subscription fails; the gateway then starts it again.
pub fn run_relay(args: &[String]) -> Result<i32, String> {
    let options = parse(args)?;
    unsafe { libc::umask(0o077) };
    // The gateway's lifetime lock is inherited as an open descriptor. Keep it
    // in this process only, so a command the relay started cannot hold it
    // after the relay is gone.
    close_inherited_on_exec()?;
    let cli = std::env::current_exe().map_err(|error| error.to_string())?;
    let root = std::path::absolute(&options.state).map_err(|error| error.to_string())?;
    let mut relay = Relay::new(options, cli, root)?;
    let lock = OpenOptions::new()
        .create(true)
        .append(true)
        .open(relay.root.join("lock"))
        .map_err(|error| error.to_string())?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Ok(0);
    }
    // Read state after taking the lock (another run may just have finished).
    relay.load()?;
    if relay.left() {
        return Ok(0);
    }
    loop {
        let mut stream = Stream::open(&relay)?;
        let result = session(&mut relay, &mut stream);
        stream.close();
        result?;
        if relay.left() {
            return Ok(0);
        }
        eprintln!("decision watch ended; subscribing again");
    }
}
