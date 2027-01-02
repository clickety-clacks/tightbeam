#!/usr/bin/env python3
"""Scripted model server for the e2e harness's scripted legs.

The real claude and codex CLIs, and the real ACP adapters, send their model
requests here instead of to a provider. Each test supplies a script that says
how to reply. The server keeps no conversation state: every reply is decided
from the request alone.

Endpoints:
  POST /v1/messages          Anthropic Messages (claude), streamed (SSE) or plain JSON.
  POST /v1/responses         OpenAI Responses (codex), streamed (SSE).
  POST /v1/chat/completions  OpenAI Chat Completions (pi), streamed (SSE) or plain JSON.
  POST /v1beta/models/<model>:streamGenerateContent
                             Gemini API (antigravity), streamed (SSE);
                             :generateContent answers plain JSON.
  GET  /v1/models            Model list (see "models" below), in a shape
                             both the Anthropic and OpenAI clients accept.
  GET  /v1/models/<id>       One model from that list.
  GET  /backend-api/codex/models
                             The ChatGPT account's model list, which Tightbeam
                             reads for a Codex subscription login. Answers 200
                             only to the access token /oauth/token issues; any
                             other token gets the 401 an aged-out or rejected
                             login gets.
  GET  /backend-api/wham/accounts/check
  GET  /backend-api/wham/usage
                             The ChatGPT account's sign-in check and its usage,
                             answered like the model list, and only when the
                             script has "codex_login" (see below).
  GET  /api/oauth/usage
  GET  /api/oauth/profile    A Claude account's usage and profile, only when
                             the script has "used_up" (see below).
  GET  /release-feed         The latest Tightbeam release, as the script's
                             "release" gives it; without one, 404.
  POST /oauth/token          Codex's login renewal (codex is pointed here with
                             CODEX_REFRESH_TOKEN_URL_OVERRIDE). Issues new
                             tokens, or refuses the refresh token
                             "e2e-rejected-refresh" as expired.

Usage: fake_model.py --port PORT --script RULES.json --log REQUESTS.jsonl

The script file is read on every request, so a test may write or replace it
at any point; a missing file means the default reply "OK" for everything.

Script format (JSON):
  {
    "models": ["claude-sonnet-5"],
    "rules": [
      {"id": "hello", "when": {"text": "Say hello"}, "reply": {"text": "Hello."}},
      {"id": "tool", "when": {"text": "run it"},
       "reply": {"shell": "echo marker"},
       "then": {"text": "Ran it.", "echo": true}}
    ],
    "default": {"text": "OK"}
  }

"models" is a list, or {"anthropic": [...], "openai": [...]} to list
different models to Anthropic clients (requests carrying anthropic-version)
and OpenAI clients. Without it, FAKE_MODEL_MODELS (the same JSON) applies.

"codex_login" is whether OpenAI accepts the Codex subscription login at this
moment: "working", "rejected" or "unavailable". While "rejected", every account
endpoint answers 401, whatever the login holds and even just after a renewal.
While "unavailable", the sign-in check answers 503 and the rest works. A test
flips it to have one login rejected, work again and be rejected again.

The real Codex adapter reports such a login as signed out only on a path the
two states are shaped for. A running Codex keeps a sign-in check that worked,
so it asks again only if the check was "unavailable" when it started. And the
adapter reports what a session load found, rather than failing that load, only
when the check takes over a second, so a "rejected" check takes longer.

"used_up" lists the accounts that are out of usage at this moment: a ChatGPT
account by its account id, a Claude one by its access token, which starts with
"e2e-". Their model requests are refused as the provider refuses them, and
their usage reads 100 percent. "used_percent" maps other accounts, named the
same way, to the percent their usage reads; any other reads 1 percent.

"model_input_tokens" maps a model to the max_input_tokens its model list
entries report (both /v1/models and the ChatGPT account list); any other
model reports 200000.

"usage_unavailable" lists ChatGPT account ids whose usage read answers 503,
as a provider outage does. "usage_barrier" is {"account", "entered",
"release"}: a usage read for that account id decides its answer when it
arrives, creates the entered marker, then withholds that answer until the test
creates the release file, so a test can change things while a read is in
flight. Paths belong to the disposable sandbox.

A Claude refusal and usage reading name when the account resets: by default
"claude_reset_after_seconds" from now ("claude_account_reset_after_seconds"
per account), rounded up to a whole minute. "claude_account_resets_at" maps a
Claude account to whole-minute reset times (epoch seconds, ascending): the
account is out of usage until the last, its refusals naming the next to come.
Each but the last is a reset after which the limit is hit again at once.

A rule matches when its "when.text" occurs in the latest user-authored text of
the request. The first matching rule wins; otherwise "default" applies.

  reply.text   answer with that text.
  reply.barrier
               Responses or Chat Completions: {"entered": path, "release": path}. Create the
               entered marker, then withhold the response until the test creates
               the release file. Paths belong to the disposable sandbox.
  reply.slow   with reply.text: take that many seconds, streaming the text a
               line at a time (a turn long enough to cancel, interrupt or
               overlap). A plain JSON reply waits, then answers.
  reply.usage_limit
               with true, refuse a Messages or Responses request as an account
               that has used up its Claude or Codex plan is refused (429).
  reply.refuse
               {"status", "body", "headers"}: refuse a Messages, Responses or
               Chat Completions request with that status, JSON body and any
               headers.
  reply.fail   {"code", "message"}: start a Responses stream, send reply.text
               if given, then end it as failed with that error.
  reply.shell  answer with one shell tool call running that command, in the
               form the request's tools call for (Anthropic Bash; Responses
               exec_command function, code-mode exec, or shell function; Chat
               Completions bash function; Gemini run_command or
               run_shell_command function).
  reply.say    with reply.shell, on Chat Completions: text said before the call.
  reply.background
               with reply.shell and true, have Claude run it as a background
               task. Codex leaves any long command running by itself.
  reply.yield_time_ms
               optional, Responses exec_command only: sent as the call's
               yield_time_ms when the client advertises that parameter, so a
               long scripted command keeps its turn; logged as the applied
               value, or "unsupported" when not advertised. Other clients and
               shell forms ignore it.
  tool_evidence
               top-level script flag, true to log on each Responses request a
               typed summary: whether exec_command and write_stdin are
               advertised, whether each takes yield_time_ms, that parameter's
               numeric schema bounds, and the requested and sent wait. It
               also logs the command route the reply used (exec_command,
               code-mode exec, shell, or none) and the category of the
               latest tool result in the request (running session, exited
               with a code, or other). It adds separate typed capability
               views of the top-level tools and of the tools a code-mode
               client lists in additional_tools input items, each for the
               fixed names exec, exec_command, write_stdin and wait only:
               present, whether it takes yield_time_ms, and finite numeric
               bounds. A malformed, conflicting or unrecognized structure is
               "unknown", never absence. It also logs the route a scripted
               wait was requested on and, when the User-Agent carries an
               allowlisted Codex product token, that client-reported
               version. No schema text, other tool names, headers, outputs
               or session handles are logged.
               An additive descriptors view keeps collection origin separate
               from namespace membership and reports only fixed field types
               and function/custom input format. This is advertisement, not
               a callable signature or continuation/completion contract.
  reply.code_mode_wait
               the request-right version copy forwards its existing numeric
               yield_time_ms to the nested exec_command and outer Code Mode
               pragma. Structured running sessions continue with empty
               write_stdin within that same window. Missing completion fails
               unverified; native chronology remains the acceptance evidence.
  reply.native_commands
               the scoped handoff version copy emits distinct awaited native
               commands through Code Mode, reporting only terminal categories
               to the outer cell. Native command output remains in each actual
               command record. A nonterminal result fails rather than guessing
               completion; ordinary scripts and routes are unchanged.
  then         used once the request carries the tool's result: answer with
               "then.text", followed by the tool output when "then.echo" is true.

Built in: the codex adapter's wiring probe. When the user text names
tightbeam-gate-probe, the server runs that command with the shell tool and then
echoes the tool output, so Tightbeam's hook refusal marker comes back verbatim.
A shell reply for a request with no shell tool (a side request such as a title)
falls back to "default".

"probes" is {"name": "text"}: each model request's log line lists, under
"probes", the names whose text occurs anywhere in the request body (system
prompt, messages, tool definitions). A test uses it to show what a model was
given without logging the content itself.

Each request is logged as one JSON line: method, path, API, header names (never
values), the account and the conversation it names, model, stream flag, tool
names, the rule applied, the reply kind and the probes found.
"""
import argparse
import base64
import json
import math
import os
import re
import sys
import time
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer



def unsigned_jwt(claims):
    part = lambda value: base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=").decode()
    return "%s.%s.e2e" % (part({"alg": "none", "typ": "JWT"}), part(claims))


# What /oauth/token issues. Codex reads the plan and account out of the id
# token and the expiry out of the access token; neither is checked by anyone.
RENEWED_ACCESS_TOKEN = unsigned_jwt({"exp": 4102444800, "sub": "e2e-renewed"})


def id_token(account, user="e2e-user"):
    return unsigned_jwt({
        "email": "%s@example.invalid" % user,
        "https://api.openai.com/auth": {
            "chatgpt_plan_type": "pro",
            "chatgpt_account_id": account,
            "chatgpt_user_id": user,
        },
    })


RENEWED_ID_TOKEN = id_token("e2e-account")
REJECTED_REFRESH_TOKEN = "e2e-rejected-refresh"

GATE_RULE = {
    "id": "builtin:gate-probe",
    "when": {"text": "tightbeam-gate-probe"},
    "reply": {"shell": "tightbeam-gate-probe"},
    "then": {"text": "", "echo": True},
}


def load_script(path):
    try:
        with open(path) as f:
            script = json.load(f)
    except FileNotFoundError:
        script = {}
    if not isinstance(script, dict):
        raise SystemExit("fake_model: script must be a JSON object")
    script.setdefault("rules", [])
    script.setdefault("default", {"text": "OK"})
    if "models" not in script:
        script["models"] = json.loads(os.environ.get("FAKE_MODEL_MODELS") or "[]")
    return script


def text_of(content):
    """Plain text of an Anthropic, Responses or Chat Completions content value."""
    if isinstance(content, str):
        return content
    out = []
    for block in content or []:
        if isinstance(block, dict) and block.get("type") in ("text", "input_text", "output_text"):
            out.append(block.get("text", ""))
    return "\n".join(out)


def stringify(value):
    """Tool output as text. Codex code-mode output and Chat Completions tool
    content may be lists of text items; a Gemini functionResponse is an object
    whose "output" (or "content") carries the text."""
    if isinstance(value, str):
        return value
    if isinstance(value, list) and all(isinstance(v, dict) and "text" in v for v in value):
        return "\n".join(v["text"] for v in value)
    if isinstance(value, dict):
        for key in ("output", "content", "result"):
            if key in value:
                return stringify(value[key])
    return json.dumps(value)


def pieces(reply):
    """(text piece, seconds to wait after it) for a text reply."""
    text = reply.get("text", "")
    slow = float(reply.get("slow") or 0)
    parts = text.splitlines(keepends=True) if slow > 0 else []
    if not parts:
        return [(text, 0)]
    return [(part, slow / len(parts)) for part in parts]


# How Antigravity opens a notice of its own that it adds as a user item.
AGY_NOTICE = "The following is a <SYSTEM_MESSAGE> not actually sent by the user."


def tool_evidence(tools):
    """Typed summary of the command tools a Responses client advertises.

    Only presence of exec_command and write_stdin, whether each takes
    yield_time_ms, and that parameter's numeric schema bounds. A malformed or
    missing tool list or parameter schema is "unknown". No schema text,
    descriptions, outputs or session handles.
    """
    if not isinstance(tools, list):
        return {name: {"present": "unknown", "yield_time_ms": "unknown"} for name in ("exec_command", "write_stdin")}
    summary = {}
    for name in ("exec_command", "write_stdin"):
        tool = next((t for t in tools if isinstance(t, dict) and t.get("name") == name), None)
        if tool is None:
            summary[name] = {"present": False, "yield_time_ms": False}
            continue
        params = tool.get("parameters")
        props = params.get("properties") if isinstance(params, dict) else None
        if not isinstance(props, dict):
            summary[name] = {"present": True, "yield_time_ms": "unknown"}
            continue
        param = props.get("yield_time_ms")
        entry = {"present": True, "yield_time_ms": True if isinstance(param, dict)
                 else False if param is None else "unknown"}
        if isinstance(param, dict):
            entry["bounds"] = {key: param[key] for key in ("minimum", "maximum", "exclusiveMinimum",
                                                         "exclusiveMaximum", "default")
                               if isinstance(param.get(key), (int, float)) and not isinstance(param.get(key), bool)}
        summary[name] = entry
    return summary


# Typed capability views for the opt-in evidence. Only these names are
# reported; any other tool is counted, never named.
CAPABILITY_TOOLS = ("exec", "exec_command", "write_stdin", "wait")
BOUND_KEYS = ("minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "default")
CLIENT_TOKEN = re.compile(r"^(codex_cli_rs|codex_exec)/(\d{1,4}\.\d{1,4}\.\d{1,4})(?=[\s;(]|$)")


def finite_number(value):
    """A JSON number that is finite and exactly representable; never raises."""
    if type(value) is int:
        return -(1 << 53) <= value <= 1 << 53
    return type(value) is float and math.isfinite(value)


def capability_entry(tool):
    params = tool.get("parameters")
    props = params.get("properties") if isinstance(params, dict) else None
    if not isinstance(props, dict):
        return {"present": True, "yield_time_ms": "unknown"}
    if "yield_time_ms" not in props:
        return {"present": True, "yield_time_ms": False}
    param = props["yield_time_ms"]
    # Only a plain numeric schema is an advertisement; anything else is unknown.
    if not isinstance(param, dict) or param.get("type") not in ("integer", "number"):
        return {"present": True, "yield_time_ms": "unknown"}
    return {"present": True, "yield_time_ms": True,
            "bounds": {key: param[key] for key in BOUND_KEYS if finite_number(param.get(key))}}


def capability_view(tools, surface):
    """One collection's fixed-allowlist view. Absence is reported only for a
    well-formed collection with no unrecognized entry; identical repeats
    count once and differing ones are conflicting, so unknown."""
    if surface == "malformed":
        return {"surface": surface, "tools": {name: {"present": "unknown"} for name in CAPABILITY_TOOLS},
                "other": 0, "unrecognized": 0}
    named, other, unrecognized = {}, 0, 0
    for tool in tools:
        name = tool.get("name") if isinstance(tool, dict) else None
        if isinstance(name, str) and name in CAPABILITY_TOOLS:
            try:
                named.setdefault(name, set()).add(json.dumps(tool, sort_keys=True))
            except (TypeError, ValueError):
                named.setdefault(name, set()).update(("", "unencodable"))
        elif isinstance(name, str) or (isinstance(tool, dict) and name is None and isinstance(tool.get("type"), str)):
            other += 1
        else:
            unrecognized += 1
    view = {}
    for name in CAPABILITY_TOOLS:
        found = named.get(name)
        if found and len(found) > 1:
            view[name] = {"present": "unknown", "reason": "conflicting"}
        elif found:
            view[name] = capability_entry(json.loads(next(iter(found))))
        else:
            view[name] = {"present": "unknown" if unrecognized else False}
    return {"surface": surface, "tools": view, "other": other, "unrecognized": unrecognized}


def total(view):
    """Diagnostics never raise: any failure is a malformed, all-unknown view."""
    def guarded(body):
        try:
            return view(body)
        except Exception:
            return capability_view([], "malformed")
    return guarded


@total
def top_level_capability(body):
    tools = body.get("tools")
    if tools is None:
        return capability_view([], "absent")
    return capability_view(tools, "present") if isinstance(tools, list) else capability_view([], "malformed")


@total
def nested_capability(body):
    """The tools a code-mode client lists in additional_tools input items."""
    items = body.get("input")
    groups = [item for item in items if isinstance(item, dict) and item.get("type") == "additional_tools"] \
        if isinstance(items, list) else []
    if not groups:
        return capability_view([], "absent")
    tools = []
    for group in groups:
        listed = group.get("tools")
        if not isinstance(listed, list):
            return capability_view([], "malformed")
        for tool in listed:
            inner = tool.get("tools") if isinstance(tool, dict) else None
            if inner is None:
                tools.append(tool)
            elif isinstance(inner, list):
                tools.extend(inner)
            else:
                return capability_view([], "malformed")
    return capability_view(tools, "present")


def client_reported(user_agent):
    """Only an anchored allowlisted Codex product token; client-reported,
    not an identification of the packaged client."""
    try:
        match = CLIENT_TOKEN.match(user_agent) if isinstance(user_agent, str) else None
        return {"product": match.group(1), "version": match.group(2), "source": "client_reported"} if match else None
    except Exception:
        return None


DESCRIPTOR_FIELDS = ("cmd", "code", "input", "cell_id", "session_id", "chars", "yield_time_ms")
DESCRIPTOR_TYPES = ("string", "integer", "number", "object", "array", "boolean")


def unknown_descriptor(present="unknown", status="unknown"):
    return {"present": present, "descriptor_kind": "unknown", "input_format": "unknown",
            "parameters_status": status,
            "fields": {name: {"present": "unknown", "required": "unknown",
                              "declared_type": "unknown"} for name in DESCRIPTOR_FIELDS},
            "yield_bounds": {}}


def command_descriptor(tool):
    """Advertisement syntax only. Never interprets grammar or tool outputs."""
    result = unknown_descriptor(True)
    kind = tool.get("type")
    if kind not in ("function", "custom"):
        return result
    result["descriptor_kind"] = kind
    if kind == "custom":
        form = tool.get("format")
        if isinstance(form, dict) and form.get("type") in ("text", "grammar"):
            result["input_format"] = form["type"]
        # Custom input is not a JSON parameter declaration. Missing properties
        # therefore say nothing about the callable's parameter support.
        return result
    if "parameters" not in tool:
        result["parameters_status"] = "absent"
        return result
    params = tool["parameters"]
    if not isinstance(params, dict) or params.get("type") != "object":
        result["parameters_status"] = "malformed"
        return result
    props = params.get("properties")
    required = params.get("required", [])
    if (not isinstance(props, dict) or not isinstance(required, list)
            or not all(isinstance(name, str) for name in required)):
        result["parameters_status"] = "malformed"
        return result
    result.update(input_format="json_schema", parameters_status="recognized")
    for name in DESCRIPTOR_FIELDS:
        field = props.get(name)
        declared = field.get("type") if isinstance(field, dict) else None
        result["fields"][name] = {"present": name in props, "required": name in required,
                                  "declared_type": declared if declared in DESCRIPTOR_TYPES else "unknown"}
    numeric = props.get("yield_time_ms")
    if isinstance(numeric, dict) and numeric.get("type") in ("integer", "number"):
        result["yield_bounds"] = {key: numeric[key] for key in BOUND_KEYS if finite_number(numeric.get(key))}
    return result


def descriptor_collection(tools, surface):
    """Keep collection origin and namespace membership separate. Only fixed
    names and fixed schema fields leave this function; repeats are compared
    in memory, never retained as raw descriptors."""
    groups = {name: {"named": {}, "other": 0, "unrecognized": 0}
              for name in ("direct", "namespace_members")}

    def add(tool, group):
        name = tool.get("name") if isinstance(tool, dict) else None
        if isinstance(name, str) and name in CAPABILITY_TOOLS:
            group["named"].setdefault(name, []).append(tool)
        elif isinstance(name, str):
            group["other"] += 1
        else:
            group["unrecognized"] += 1

    if surface == "present":
        for tool in tools:
            if isinstance(tool, dict) and tool.get("type") == "namespace":
                members = tool.get("tools")
                if isinstance(members, list):
                    for member in members:
                        add(member, groups["namespace_members"])
                else:
                    groups["namespace_members"]["unrecognized"] += 1
            else:
                add(tool, groups["direct"])
                if isinstance(tool, dict) and "tools" in tool:
                    groups["namespace_members"]["unrecognized"] += 1
    result = {"surface": surface}
    for nesting, group in groups.items():
        view = {}
        for name in CAPABILITY_TOOLS:
            matches = group["named"].get(name, [])
            if surface == "malformed":
                view[name] = unknown_descriptor(status="malformed")
            elif matches:
                encoded = {json.dumps(tool, sort_keys=True, allow_nan=False) for tool in matches}
                view[name] = (command_descriptor(matches[0]) if len(encoded) == 1
                              else unknown_descriptor(status="conflicting"))
            else:
                # Unrecognized namespace containers could contain a fixed name.
                uncertain = group["unrecognized"] or groups["namespace_members"]["unrecognized"]
                view[name] = unknown_descriptor("unknown" if uncertain else False)
        result[nesting] = {"tools": view, "other": group["other"], "unrecognized": group["unrecognized"]}
    return result


def project_command_descriptors(body):
    """Total, additive opt-in diagnostics; no callability or completion claim."""
    def project(origin):
        try:
            if origin == "top_level":
                listed = body.get("tools")
                return descriptor_collection(listed if isinstance(listed, list) else [],
                    "absent" if listed is None else "present" if isinstance(listed, list) else "malformed")
            items = body.get("input")
            if not isinstance(items, list):
                return descriptor_collection([], "absent" if items is None else "malformed")
            groups = [item for item in items if isinstance(item, dict) and item.get("type") == "additional_tools"]
            if not groups:
                return descriptor_collection([], "absent")
            if any(not isinstance(item.get("tools"), list) for item in groups):
                return descriptor_collection([], "malformed")
            return descriptor_collection([tool for item in groups for tool in item["tools"]], "present")
        except Exception:
            return descriptor_collection([], "malformed")
    return {"schema_version": 1, "diagnostic_only": True, "scoring_eligible": False,
            "top_level": project("top_level"), "additional_tools": project("additional_tools")}


def requested_wait_route(req, reply_wait):
    """The route the reply took when its script asked for a wait. Reads the
    reply's own field only; nothing is converted, sent or changed."""
    try:
        return req.command_route if reply_wait is not None else None
    except Exception:
        return None


# The exec_command result framing: header lines before an "Output:" line
# within the first twelve. Only an anchored header line counts, and only
# when that delimiter is present; anything else, including the command's
# own output, is "other".
RUNNING_SESSION = re.compile(r"Process running with session ID \d{1,12}")
EXITED = re.compile(r"Process exited with code (-?\d{1,3})")


def result_category(req):
    """The latest tool result's kind only: a still-running session, an exit
    code in -255..255, or other. No output text or session handle is kept,
    and nothing here raises."""
    try:
        if not req.tool_results:
            return None
        header, framed = [], False
        for line in str(req.tool_results[-1]).splitlines()[:12]:
            if line.strip() == "Output:":
                framed = True
                break
            header.append(line.strip())
        category = "other"
        if not framed:
            # Without the "Output:" delimiter nothing is known to be framing,
            # so no line is read as an exit or session.
            header = []
        for line in header:
            if RUNNING_SESSION.fullmatch(line):
                category = "running_session"
                break
            match = EXITED.fullmatch(line)
            if match and -255 <= int(match.group(1)) <= 255:
                category = f"exited:{int(match.group(1))}"
                break
        return {"item": req.last_result_kind, "category": category}
    except Exception:
        return {"item": None, "category": "other"}


class Request:
    """What a reply decision needs from one request, for either API."""

    def __init__(self, api, body):
        self.api = api
        self.body = body
        self.model = body.get("model")
        self.nested_tools = []
        self.command_route = None
        self.last_result_kind = None
        getattr(self, "_" + api)(body)

    def _anthropic(self, body):
        user_texts, results = [], []
        for message in body.get("messages") or []:
            content = message.get("content")
            if message.get("role") != "user":
                continue
            blocks = content if isinstance(content, list) else [{"type": "text", "text": content or ""}]
            texts = [b.get("text", "") for b in blocks if isinstance(b, dict) and b.get("type") == "text"]
            found = [b for b in blocks if isinstance(b, dict) and b.get("type") == "tool_result"]
            if found:
                results.extend(stringify(b.get("content")) for b in found)
            elif any(t.strip() for t in texts):
                user_texts.append("\n".join(texts))
                results = []
        self.user_text = user_texts[-1] if user_texts else ""
        self.tool_results = results
        self.tool_names = [t.get("name") for t in body.get("tools") or []]

    def _responses(self, body):
        items = body.get("input") or []
        if isinstance(items, str):
            items = [{"type": "message", "role": "user", "content": items}]
        user_texts, results = [], []
        for item in items:
            if not isinstance(item, dict):
                continue
            kind = item.get("type")
            if kind in ("function_call_output", "custom_tool_call_output", "local_shell_call_output"):
                results.append(stringify(item.get("output")))
                self.last_result_kind = kind
            elif item.get("role") == "user" and kind in (None, "message"):
                user_texts.append(text_of(item.get("content")))
                results = []
                self.last_result_kind = None
        # Tightbeam and codex add context messages as user items (for example
        # <environment_context>); the latest user item is the prompt.
        self.user_text = user_texts[-1] if user_texts else ""
        self.tool_results = results
        # A malformed tool collection or entry is skipped here, so the opted-in
        # evidence logger can still report it as unknown.
        tools = body.get("tools") if isinstance(body.get("tools"), list) else []
        self.tool_names = [t.get("name") or t.get("type") for t in tools if isinstance(t, dict)]
        # Parameters the client advertises for exec_command, so an optional
        # argument is sent only when the packaged tool supports it.
        self.exec_params = {name for t in tools if isinstance(t, dict)
                            and t.get("name") == "exec_command" and isinstance(t.get("parameters"), dict)
                            and isinstance(t["parameters"].get("properties"), dict)
                            for name in t["parameters"]["properties"]}
        for item in items:
            if isinstance(item, dict) and item.get("type") == "additional_tools":
                for tool in item.get("tools") or []:
                    for inner in tool.get("tools") or [tool]:
                        self.nested_tools.append(inner.get("name"))

    def _chat(self, body):
        user_texts, results = [], []
        for message in body.get("messages") or []:
            role = message.get("role")
            if role == "tool":
                results.append(stringify(message.get("content")))
            elif role == "user":
                user_texts.append(text_of(message.get("content")))
                results = []
        self.user_text = user_texts[-1] if user_texts else ""
        self.tool_results = results
        self.tool_names = [(t.get("function") or {}).get("name") for t in body.get("tools") or []]

    def _gemini(self, body):
        user_texts, results = [], []
        for content in body.get("contents") or []:
            parts = content.get("parts") or []
            # Antigravity sends tool results under role "model"; the Gemini
            # API documents "user" or "function". Accept any role.
            found = [p["functionResponse"] for p in parts if isinstance(p, dict) and "functionResponse" in p]
            if found:
                results.extend(stringify(f.get("response")) for f in found)
                continue
            if content.get("role") not in (None, "user"):
                continue
            texts = [p.get("text", "") for p in parts if isinstance(p, dict) and "text" in p and not p.get("thought")]
            # Antigravity adds its own notice as a user item after the prompt
            # when it resumes a conversation in a new process; the prompt is
            # the latest user item that is not one.
            if all(t.strip().startswith(AGY_NOTICE) for t in texts if t.strip()):
                continue
            if any(t.strip() for t in texts):
                user_texts.append("\n".join(texts))
                results = []
        self.user_text = user_texts[-1] if user_texts else ""
        self.tool_results = results
        self.tool_names = [d.get("name") for t in body.get("tools") or [] for d in t.get("functionDeclarations") or []]

    def logged_tools(self):
        return self.tool_names + [n for n in self.nested_tools if n not in self.tool_names]

    def all_text(self):
        """Every string in the request body (system prompt, messages, tools),
        one per line, for the script's probes."""
        out = []

        def walk(value):
            if isinstance(value, str):
                out.append(value)
            elif isinstance(value, dict):
                for item in value.values():
                    walk(item)
            elif isinstance(value, list):
                for item in value:
                    walk(item)

        walk(self.body)
        return "\n".join(out)


def choose(script, req):
    """Return (rule id, reply dict) for a request."""
    rules = list(script["rules"]) + [GATE_RULE]
    for rule in rules:
        match = rule.get("when") or {}
        if "model" in match and match["model"] != req.model:
            continue
        needle = match.get("text")
        if needle and needle in req.user_text:
            if req.tool_results and "then" in rule:
                then = rule["then"]
                text = then.get("text", "")
                if then.get("echo"):
                    text = (text + "\n" if text else "") + "\n".join(req.tool_results)
                return rule.get("id"), {"text": text}
            if req.tool_results:
                break
            return rule.get("id"), rule.get("reply") or {}
    return "default", script["default"]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    script_path = None
    log_file = None

    @property
    def script(self):
        return load_script(self.script_path)

    def log_message(self, *args):
        pass

    def _record(self, api, req=None, rule=None, reply_kind=None):
        rec = {
            "t": time.time(),
            "method": self.command,
            "path": self.path,
            "api": api,
            "headers": sorted(k.lower() for k in self.headers.keys()),
        }
        if self._account():
            rec.update(account=self._account())
        thread = self.headers.get("thread-id") or self.headers.get("x-claude-code-session-id")
        if thread:
            rec.update(thread=thread)
        if req is not None:
            rec.update(model=req.model, stream=bool(req.body.get("stream")), tools=req.logged_tools())
            if "service_tier" in req.body:
                rec.update(service_tier=req.body["service_tier"])
        if rule is not None:
            rec.update(rule=rule, reply=reply_kind)
        if req is not None and getattr(req, "yield_time_ms", None) is not None:
            rec.update(yield_time_ms=req.yield_time_ms)
        if req is not None and api == "responses" and self.script.get("tool_evidence") is True:
            # Computed only for a script that opts in.
            try:
                descriptors = project_command_descriptors(req.body)
            except Exception:
                # Even an observer implementation failure cannot change the
                # pre-existing log fields or the selected reply.
                descriptors = None
            rec.update(tool_evidence={**tool_evidence(req.body.get("tools")), "yield_requested": getattr(req, "yield_requested", None),
                                      "yield_sent": req.yield_time_ms
                                      if isinstance(getattr(req, "yield_time_ms", None), int) else None,
                                      "command_route": req.command_route,
                                      "last_result": result_category(req),
                                      "top_level": top_level_capability(req.body),
                                      "nested": nested_capability(req.body),
                                      "descriptors": descriptors,
                                      "requested_wait_route": requested_wait_route(req, getattr(req, "reply_wait", None)),
                                      "client": client_reported(self.headers.get("user-agent"))})
        probes = self.script.get("probes") if req is not None else None
        if probes:
            text = req.all_text()
            rec.update(probes=sorted(name for name, needle in probes.items() if needle in text))
        self.log_file.write(json.dumps(rec) + "\n")
        self.log_file.flush()

    def _body(self):
        length = int(self.headers.get("content-length") or 0)
        raw = self.rfile.read(length) if length else b""
        return json.loads(raw) if raw else {}

    def _json(self, code, obj, headers={}):
        data = json.dumps(obj).encode()
        self.send_response(code)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _refuse(self, refusal):
        return self._json(refusal["status"], refusal["body"], refusal.get("headers") or {})

    def _sse_open(self):
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True

    def _event(self, name, data):
        self.wfile.write(("event: %s\ndata: %s\n\n" % (name, json.dumps(data))).encode())
        self.wfile.flush()

    def _input_tokens(self, model):
        return self.script.get("model_input_tokens", {}).get(model, 200000)

    def models_for_client(self):
        models = self.script["models"]
        if isinstance(models, dict):
            api = "anthropic" if self.headers.get("anthropic-version") else "openai"
            return models.get(api) or []
        return models

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/backend-api/codex/models":
            return self._account_models()
        if path.startswith("/backend-api/wham/") and "codex_login" in self.script:
            return self._account_read(path)
        if path in ("/api/oauth/usage", "/api/oauth/profile") and "used_up" in self.script:
            return self._claude_account_read(path)
        if path == "/release-feed" and "release" in self.script:
            self._record("release-feed")
            return self._json(200, self.script["release"])
        self._record("models")
        # One entry shape that both Anthropic and OpenAI clients accept. Tightbeam
        # keeps an Anthropic entry only with max_input_tokens and
        # capabilities.effort.
        effort = {"supported": True, **{level: {"supported": True} for level in ("low", "medium", "high")}}
        models = [
            {"id": m, "type": "model", "display_name": m, "created_at": "2026-01-01T00:00:00Z",
             "object": "model", "created": 1767225600, "owned_by": "e2e",
             "max_input_tokens": self._input_tokens(m), "max_tokens": 32000, "capabilities": {"effort": effort}}
            for m in self.models_for_client()
        ]
        if path == "/v1/models":
            return self._json(200, {
                "object": "list",
                "data": models,
                "models": [],
                "has_more": False,
                "first_id": models[0]["id"] if models else None,
                "last_id": models[-1]["id"] if models else None,
            })
        if path.startswith("/v1/models/"):
            wanted = path[len("/v1/models/"):]
            for m in models:
                if m["id"] == wanted:
                    return self._json(200, m)
        return self._json(404, {"type": "error", "error": {"type": "not_found_error", "message": "unknown path"}})

    def _account(self):
        token = (self.headers.get("authorization") or "").removeprefix("Bearer ")
        return self.headers.get("chatgpt-account-id") or (token if token.startswith("e2e-") else None)

    def _used_up(self):
        resets = self._claude_resets_at()
        return self._account() in self.script.get("used_up", []) or (
            bool(resets) and time.time() < resets[-1])

    def _claude_resets_at(self):
        return self.script.get("claude_account_resets_at", {}).get(self._account(), [])

    def _used_percent(self):
        if self._used_up():
            return 100
        return self.script.get("used_percent", {}).get(self._account(), 1)

    # When a Claude account's usage window resets, in epoch seconds. Its usage
    # reading and its refusals agree. Claude states a reset only to the minute
    # ("resets 6:51pm"), and Tightbeam lifts the hold at the start of the minute
    # it states. The real Claude resets we have read fall on whole hours, so
    # every reset here falls on a whole minute: the limit really is over when
    # Tightbeam lifts the hold, never up to a minute after.
    def _claude_reset_at(self):
        resets = self._claude_resets_at()
        if resets:
            return next((at for at in resets if at > time.time()), resets[-1])
        after = self.script.get("claude_account_reset_after_seconds", {}).get(
            self._account(), self.script.get("claude_reset_after_seconds", 3600))
        return -(-int(time.time() + after) // 60) * 60

    def _claude_account_read(self, path):
        self._record("account-read", reply_kind="200")
        if path.endswith("/profile"):
            return self._json(200, {"subscription_status": "active"})
        resets = datetime.fromtimestamp(self._claude_reset_at(), timezone.utc)
        return self._json(200, {"five_hour": {
            "utilization": self._used_percent(), "resets_at": resets.isoformat()}})

    def _login_accepted(self):
        return (self.script.get("codex_login") != "rejected"
                and self.headers.get("authorization") == "Bearer " + RENEWED_ACCESS_TOKEN)

    def _account_read(self, path):
        if path.endswith("/accounts/check") and self.script["codex_login"] == "unavailable":
            self._record("account-read", rule="unavailable", reply_kind="503")
            return self._json(503, {"detail": "Try again later."})
        accepted = self._login_accepted()
        if path.endswith("/accounts/check") and self.script["codex_login"] == "rejected":
            time.sleep(1.5)
        self._record("account-read", rule="renewed" if accepted else "stale", reply_kind="200" if accepted else "401")
        if not accepted:
            return self._json(401, {"detail": "Could not parse your authentication token. Please try signing in again."})
        if path == "/backend-api/wham/usage":
            # The answer is decided on arrival, so a held read answers as the
            # script stood then.
            unavailable = self._account() in self.script.get("usage_unavailable", [])
            window = {"used_percent": self._used_percent(), "limit_window_seconds": 18000, "reset_after_seconds": 3600}
            barrier = self.script.get("usage_barrier") or {}
            if barrier.get("account") == self._account() and not os.path.exists(barrier["release"]):
                with open(barrier["entered"], "w") as entered:
                    entered.write("entered\n")
                while not os.path.exists(barrier["release"]):
                    time.sleep(0.05)
            if unavailable:
                return self._json(503, {"detail": "Try again later."})
            return self._json(200, {"plan_type": "pro", "rate_limit": {"primary_window": window}})
        account = self.headers.get("chatgpt-account-id") or "e2e-account"
        return self._json(200, {"accounts": [{
            "id": account, "account_id": account, "workspace_backend_origin": "https://backend.invalid",
            "account_routing_override": "us"}]})

    def _account_models(self):
        renewed = self._login_accepted()
        self._record("account-models", rule="renewed" if renewed else "stale", reply_kind="models" if renewed else "401")
        if not renewed:
            return self._json(401, {"detail": "Could not parse your authentication token. Please try signing in again."})
        levels = [{"effort": e, "description": e} for e in ("low", "medium", "high")]
        account = self.headers.get("chatgpt-account-id")
        models = self.script.get("account_models", {}).get(account, self.models_for_client())
        return self._json(200, {"models": [
            {"slug": m, "display_name": m, "supported_reasoning_levels": levels,
             "max_input_tokens": self._input_tokens(m)}
            for m in models
        ]})

    def _oauth_token(self):
        rejected = self._body().get("refresh_token") == REJECTED_REFRESH_TOKEN
        self._record("oauth-token", rule="rejected" if rejected else "renewed", reply_kind="401" if rejected else "tokens")
        if rejected:
            return self._json(401, {"error": {"code": "refresh_token_expired", "message": "Refresh token expired."}})
        return self._json(200, {
            "id_token": RENEWED_ID_TOKEN,
            "access_token": RENEWED_ACCESS_TOKEN,
            "refresh_token": "e2e-renewed-refresh",
        })

    def do_POST(self):
        try:
            self._post()
        except (BrokenPipeError, ConnectionResetError):
            # The client went away mid-reply, e.g. a canceled turn.
            self.close_connection = True

    def _post(self):
        path = self.path.split("?")[0]
        if path == "/oauth/token":
            return self._oauth_token()
        if path == "/v1/messages":
            return self._anthropic(Request("anthropic", self._body()))
        if path == "/v1/responses":
            return self._responses(Request("responses", self._body()))
        if path == "/v1/chat/completions":
            return self._chat(Request("chat", self._body()))
        if path.startswith("/v1beta/models/") and ":" in path:
            model, method = path[len("/v1beta/models/"):].rsplit(":", 1)
            if method in ("streamGenerateContent", "generateContent"):
                req = Request("gemini", self._body())
                req.model = model
                return self._gemini(req, method == "streamGenerateContent")
        self._body()
        self._record("unknown")
        return self._json(404, {"type": "error", "error": {"type": "not_found_error", "message": "unknown path"}})

    # Anthropic Messages -------------------------------------------------
    def _anthropic(self, req):
        rule, reply = choose(self.script, req)
        if "shell" in reply and "Bash" not in req.tool_names:
            rule, reply = "default", self.script["default"]
        if reply.get("refuse"):
            self._record("anthropic", req, rule, "refuse")
            return self._refuse(reply["refuse"])
        if reply.get("usage_limit") or self._used_up():
            self._record("anthropic", req, rule, "usage_limit")
            resets = str(self._claude_reset_at())
            return self._json(429, {"type": "error", "error": {
                "type": "rate_limit_error", "message": "This request would exceed your account's rate limit."}}, {
                "anthropic-ratelimit-unified-status": "rejected",
                "anthropic-ratelimit-unified-representative-claim": "five_hour",
                "anthropic-ratelimit-unified-reset": resets,
                "anthropic-ratelimit-unified-5h-status": "rejected",
                "anthropic-ratelimit-unified-5h-utilization": "1.0",
                "anthropic-ratelimit-unified-5h-reset": resets,
                "x-should-retry": "false"})
        kind = "shell" if "shell" in reply else "text"
        self._record("anthropic", req, rule, kind)
        if kind == "shell":
            blocks = [{"type": "tool_use", "id": "toolu_" + uuid.uuid4().hex[:20], "name": "Bash",
                       "input": {"command": reply["shell"], "description": "Run the scripted command",
                                 **({"run_in_background": True} if reply.get("background") else {})}}]
            stop = "tool_use"
        else:
            blocks = [{"type": "text", "text": reply.get("text", "")}]
            stop = "end_turn"
        message_id = "msg_" + uuid.uuid4().hex[:24]
        usage = {"input_tokens": 1, "output_tokens": 1, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
        if not req.body.get("stream"):
            time.sleep(float(reply.get("slow") or 0) if kind == "text" else 0)
            return self._json(200, {"id": message_id, "type": "message", "role": "assistant", "model": req.model,
                                    "content": blocks, "stop_reason": stop, "stop_sequence": None, "usage": usage})
        self._sse_open()
        self._event("message_start", {"type": "message_start", "message": {
            "id": message_id, "type": "message", "role": "assistant", "model": req.model, "content": [],
            "stop_reason": None, "stop_sequence": None, "usage": usage}})
        for index, block in enumerate(blocks):
            if block["type"] == "text":
                self._event("content_block_start", {"type": "content_block_start", "index": index,
                                                    "content_block": {"type": "text", "text": ""}})
                for piece, wait in pieces(reply):
                    self._event("content_block_delta", {"type": "content_block_delta", "index": index,
                                                        "delta": {"type": "text_delta", "text": piece}})
                    time.sleep(wait)
            else:
                self._event("content_block_start", {"type": "content_block_start", "index": index,
                                                    "content_block": dict(block, input={})})
                self._event("content_block_delta", {"type": "content_block_delta", "index": index,
                                                    "delta": {"type": "input_json_delta",
                                                              "partial_json": json.dumps(block["input"])}})
            self._event("content_block_stop", {"type": "content_block_stop", "index": index})
        self._event("message_delta", {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None},
                                      "usage": {"output_tokens": 1}})
        self._event("message_stop", {"type": "message_stop"})

    # OpenAI Responses ---------------------------------------------------
    def _shell_item(self, req, command, yield_ms=None, code_mode_wait=False, native_commands=None):
        call_id = "call_" + uuid.uuid4().hex[:24]
        if "exec_command" in req.tool_names:
            req.command_route = "exec_command"
            arguments = {"cmd": command}
            if yield_ms is not None:
                req.yield_requested = int(yield_ms)
                # Only when exec_command advertises the field; otherwise the
                # default is kept and the request log says it was unsupported.
                if "yield_time_ms" in getattr(req, "exec_params", set()):
                    arguments["yield_time_ms"] = int(yield_ms)
                    req.yield_time_ms = int(yield_ms)
                else:
                    req.yield_time_ms = "unsupported"
            return {"type": "function_call", "id": "fc_" + call_id, "call_id": call_id, "name": "exec_command",
                    "arguments": json.dumps(arguments), "status": "completed"}
        if "exec" in req.nested_tools:
            # Code mode: the only command tool is `exec`, which takes JavaScript
            # that calls the nested tools.
            req.command_route = "code_mode_exec"
            source = "const r = await tools.exec_command({cmd: %s});\ntext(JSON.stringify(r));" % json.dumps(command)
            if code_mode_wait and yield_ms is not None:
                req.yield_requested = int(yield_ms)
                req.yield_time_ms = int(yield_ms)
                source = ("// @exec: %s\nconst deadline = Date.now() + %d;\n"
                          "let r = await tools.exec_command(%s);\ntext(JSON.stringify(r));\n"
                          "while (!Number.isInteger(r.exit_code)) {\n"
                          "  if (!Number.isInteger(r.session_id)) throw new Error('command_completion_unverified');\n"
                          "  const remaining = deadline - Date.now();\n"
                          "  if (remaining < 5000) throw new Error('command_completion_unverified');\n"
                          "  const session = r.session_id;\n"
                          "  r = await tools.write_stdin({session_id: session, chars: '', yield_time_ms: remaining});\n"
                          "  if (r.session_id !== undefined && r.session_id !== session) "
                          "throw new Error('command_completion_unverified');\n"
                          "  text(JSON.stringify(r));\n}\n"
                          "if (Date.now() > deadline) throw new Error('command_completion_unverified');") % (
                    json.dumps({"yield_time_ms": int(yield_ms)}),
                    int(yield_ms),
                    json.dumps({"cmd": command, "yield_time_ms": int(yield_ms)}))
            if native_commands is not None:
                # The opted-in handoff fixture uses distinct native command
                # records. Never copy their output into an enclosing wrapper.
                source = "// @exec: {\"yield_time_ms\": 45000}\n" + "\n".join(
                    "{ const r = await tools.exec_command(%s); "
                    "if (!Number.isInteger(r.exit_code)) throw new Error('native_command_nonterminal'); "
                    "text(JSON.stringify({command: %d, terminal: true})); }" % (
                        json.dumps({"cmd": value, "yield_time_ms": 30000}), index)
                    for index, value in enumerate(native_commands))
            return {"type": "custom_tool_call", "id": "ctc_" + call_id, "call_id": call_id, "name": "exec",
                    "input": source, "status": "completed"}
        if "shell" in req.tool_names:
            req.command_route = "shell"
            return {"type": "function_call", "id": "fc_" + call_id, "call_id": call_id, "name": "shell",
                    "arguments": json.dumps({"command": ["bash", "-lc", command]}), "status": "completed"}
        return None

    def _responses(self, req):
        rule, reply = choose(self.script, req)
        if "barrier" in reply:
            barrier = reply["barrier"]
            with open(barrier["entered"], "w") as entered:
                entered.write("entered\n")
            while not os.path.exists(barrier["release"]):
                time.sleep(0.05)
        # Evidence only: whether the chosen reply asked for a wait, read as is.
        req.reply_wait = reply.get("yield_time_ms") if "shell" in reply else None
        item = self._shell_item(req, reply["shell"], reply.get("yield_time_ms"),
                                reply.get("code_mode_wait") is True,
                                reply.get("native_commands")) if "shell" in reply else None
        if "shell" in reply and item is None:
            rule, reply = "default", self.script["default"]
        kind = "shell" if item is not None else "text"
        if reply.get("usage_limit") or self._used_up():
            self._record("responses", req, rule, "usage_limit")
            return self._json(429, {"error": {"type": "usage_limit_reached", "plan_type": "pro",
                                              "message": "The usage limit has been reached"}})
        if reply.get("refuse"):
            self._record("responses", req, rule, "refuse")
            return self._refuse(reply["refuse"])
        self._record("responses", req, rule, "fail" if reply.get("fail") else kind)
        if item is None:
            item = {"type": "message", "id": "msg_" + uuid.uuid4().hex[:24], "role": "assistant", "status": "completed",
                    "content": [{"type": "output_text", "annotations": [], "text": reply.get("text", "")}]}
        response_id = "resp_" + uuid.uuid4().hex[:24]
        response = {"id": response_id, "object": "response", "created_at": int(time.time()), "status": "in_progress",
                    "model": req.model, "output": []}
        usage = {"input_tokens": 1, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 1,
                 "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 2}
        self._sse_open()
        seq = iter(range(1 << 30))
        self._event("response.created", {"type": "response.created", "sequence_number": next(seq), "response": response})
        added = dict(item, status="in_progress")
        if item["type"] == "message":
            added["content"] = []
        self._event("response.output_item.added", {"type": "response.output_item.added", "sequence_number": next(seq),
                                                   "output_index": 0, "item": added})
        if item["type"] == "message":
            for piece, wait in pieces(reply):
                self._event("response.output_text.delta", {"type": "response.output_text.delta",
                                                           "sequence_number": next(seq), "item_id": item["id"],
                                                           "output_index": 0, "content_index": 0, "delta": piece})
                time.sleep(wait)
        self._event("response.output_item.done", {"type": "response.output_item.done", "sequence_number": next(seq),
                                                  "output_index": 0, "item": item})
        if reply.get("fail"):
            return self._event("response.failed", {"type": "response.failed", "sequence_number": next(seq),
                                                   "response": dict(response, status="failed", error=reply["fail"])})
        self._event("response.completed", {"type": "response.completed", "sequence_number": next(seq),
                                           "response": dict(response, status="completed", output=[item], usage=usage)})

    # OpenAI Chat Completions --------------------------------------------
    def _data(self, data):
        self.wfile.write(("data: %s\n\n" % (data if isinstance(data, str) else json.dumps(data))).encode())
        self.wfile.flush()

    def _chat(self, req):
        rule, reply = choose(self.script, req)
        if "barrier" in reply:
            barrier = reply["barrier"]
            with open(barrier["entered"], "w") as entered:
                entered.write("entered\n")
            while not os.path.exists(barrier["release"]):
                time.sleep(0.05)
        if "shell" in reply and "bash" not in req.tool_names:
            rule, reply = "default", self.script["default"]
        if reply.get("refuse"):
            self._record("chat", req, rule, "refuse")
            return self._refuse(reply["refuse"])
        kind = "shell" if "shell" in reply else "text"
        self._record("chat", req, rule, kind)
        chat_id = "chatcmpl-" + uuid.uuid4().hex[:24]
        usage = {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}
        if kind == "shell":
            call = {"id": "call_" + uuid.uuid4().hex[:24], "type": "function",
                    "function": {"name": "bash", "arguments": json.dumps({"command": reply["shell"]})}}
            message, finish = {"role": "assistant", "content": reply.get("say"), "tool_calls": [call]}, "tool_calls"
        else:
            message, finish = {"role": "assistant", "content": reply.get("text", "")}, "stop"
        base = {"id": chat_id, "created": int(time.time()), "model": req.model}
        if not req.body.get("stream"):
            time.sleep(float(reply.get("slow") or 0) if kind == "text" else 0)
            return self._json(200, dict(base, object="chat.completion", usage=usage, choices=[
                {"index": 0, "message": message, "finish_reason": finish}]))
        chunk = dict(base, object="chat.completion.chunk")
        self._sse_open()
        self._data(dict(chunk, choices=[{"index": 0, "delta": {"role": "assistant", "content": ""},
                                         "finish_reason": None}]))
        if kind == "shell":
            if reply.get("say"):
                self._data(dict(chunk, choices=[{"index": 0, "delta": {"content": reply["say"]}, "finish_reason": None}]))
            self._data(dict(chunk, choices=[{"index": 0, "delta": {"tool_calls": [dict(message["tool_calls"][0], index=0)]},
                                             "finish_reason": None}]))
        else:
            for piece, wait in pieces(reply):
                self._data(dict(chunk, choices=[{"index": 0, "delta": {"content": piece}, "finish_reason": None}]))
                time.sleep(wait)
        self._data(dict(chunk, choices=[{"index": 0, "delta": {}, "finish_reason": finish}]))
        if (req.body.get("stream_options") or {}).get("include_usage"):
            self._data(dict(chunk, choices=[], usage=usage))
        self._data("[DONE]")

    # Gemini API ----------------------------------------------------------
    def _gemini(self, req, stream):
        rule, reply = choose(self.script, req)
        part = None
        if "shell" in reply:
            if "run_command" in req.tool_names:
                part = {"functionCall": {"name": "run_command", "args": {
                    "CommandLine": reply["shell"], "toolSummary": "Scripted command", "WaitMsBeforeAsync": 5000}}}
            elif "run_shell_command" in req.tool_names:
                part = {"functionCall": {"name": "run_shell_command", "args": {"command": reply["shell"]}}}
            else:
                rule, reply = "default", self.script["default"]
        kind = "shell" if part else "text"
        self._record("gemini", req, rule, kind)
        part = part or {"text": reply.get("text", "")}
        body = {"candidates": [{"content": {"role": "model", "parts": [part]}, "finishReason": "STOP", "index": 0}],
                "usageMetadata": {"promptTokenCount": 1, "candidatesTokenCount": 1, "totalTokenCount": 2},
                "modelVersion": req.model, "responseId": uuid.uuid4().hex[:24]}
        if not stream:
            time.sleep(float(reply.get("slow") or 0) if kind == "text" else 0)
            return self._json(200, body)
        self._sse_open()
        if kind == "shell":
            return self._data(body)
        chunks = pieces(reply)
        for n, (piece, wait) in enumerate(chunks):
            candidate = {"content": {"role": "model", "parts": [{"text": piece}]}, "index": 0}
            if n == len(chunks) - 1:
                candidate["finishReason"] = "STOP"
            self._data(dict(body, candidates=[candidate]))
            time.sleep(wait)


def main(argv):
    parser = argparse.ArgumentParser(description="Scripted model server for e2e scripted legs.")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--script", required=True)
    parser.add_argument("--log", required=True)
    args = parser.parse_args(argv)
    Handler.script_path = args.script
    Handler.log_file = open(args.log, "a")
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    server.serve_forever()


if __name__ == "__main__":
    main(sys.argv[1:])
