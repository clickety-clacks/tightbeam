# Archetype sandboxes

An archetype can run its agents inside an operating system sandbox. The
manifest's `[sandbox]` table says which files, network domains and credentials
the agent may use. Everything it does not grant is out of reach for the harness
and every program the harness starts.

The feature is off by default. Start the gateway with
`TIGHTBEAM_ARCHETYPE_SANDBOX=true` to use it. While it is off, publishing a
manifest with `[sandbox]` is refused, and an agent whose archetype already has
one does not start.

Enforcement is not in place on any operating system yet: until it is, an agent of
a sandboxed archetype is refused on every host. This page describes what the
manifest means and how the pieces fit.

## The manifest

```toml
[sandbox]

[sandbox.files]
read  = ["~/src/reference"]
write = ["~/src/product"]
deny  = ["~/src/product/.env"]

[sandbox.network]
domains = ["api.github.com", "*.npmjs.org", "build.example.com:8443"]

[sandbox.credentials]
env   = ["NPM_TOKEN"]
files = ["~/.config/product/token"]
```

Every key is optional. A bare `[sandbox]` is the locked-down default. An
archetype without `[sandbox]` runs as it always has.

- `files.read` and `files.write` grant a file, or a directory with everything
  in it. `files.deny` takes a path back out of a grant.
- Paths are absolute, start with `~/` (the home of the user the harness runs
  as), or are relative to the agent's workdir. There are no globs.
- A granted path that does not exist on the host at launch is skipped, with a
  line in the gateway log.
- `network.domains` takes `host`, `*.host` and `host:port`.
- `credentials.env` passes named environment variables of the harness process
  through. `credentials.files` grants reading of named files.

A change takes effect when the agent's harness next starts. Publishing a
manifest that adds or removes `[sandbox]` moves the archetype's agents in or out
at their next turn. They keep their conversations, except that a Codex agent
entering a sandbox starts a fresh one: the Codex process it leaves goes on
holding the old conversation until it is idle or restarts.

## What a sandboxed agent has without any grant

- **Files.** It reads the operating system and its toolchain (`/usr`, `/bin`,
  `/sbin`, `/lib*`, `/etc`, `/nix/store`), Node, the harness and the Tightbeam
  CLI. It reads and writes its own workdir, its harness home and a private
  temporary directory, `.tightbeam/tmp` in the workdir. The user's home, other
  agents' workdirs, `/run`, `/var` and the host's `/tmp` are hidden.
- **Network.** It reaches the Tightbeam gateway and the endpoints its harness
  needs. Programs reach them through a proxy named in `HTTP_PROXY` and
  `HTTPS_PROXY`. There is no other network and no name lookup, so a program that
  ignores those variables cannot connect. The exception is a granted port on the
  host's own loopback, such as `127.0.0.1:11434` for a local model: it answers at
  the same address inside. The agent's own servers on loopback work as usual.
- **Processes.** It sees only its own processes.
- **Environment.** It gets `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, the
  language, time zone and terminal variables, what Tightbeam sets, and what the
  harness declares.

A harness configured with an endpoint of its own, such as a custom Codex model
provider or an `ANTHROPIC_BASE_URL` in the gateway's environment, needs that
domain in `network.domains` and any variable it reads in `credentials.env`. The
same goes for a GitHub sign-in made with `tightbeam onboard github`: list
`auth/github/gh` in Tightbeam's base directory under `credentials.files`.

## Refusals

Tightbeam installs the pinned
[sandbox runtime](https://github.com/anthropics/sandbox-runtime) itself, in
`adapters/sandbox-runtime` in the host's base directory, the first time a
sandboxed agent starts there. It needs Node.js 22.12 or newer.

The host is checked at every launch, in place, as the user the harness runs as.
If anything is missing the agent does not start, and the error names it. It
never runs without its sandbox.

## Agents that share an account

Agents on one account share a harness home, so a sandboxed agent can read and
change what the harness keeps there, including the account's sign-in. Where the
harness files conversations separately, the others are hidden. Codex agents can
also read and change each other's Tightbeam instructions, which Codex reads from
one directory (`codex-context`).

| Harness | Other agents' conversations on the same account |
| --- | --- |
| Claude | Hidden. The prompt history (`history.jsonl`), `todos`, `tasks`, `plans` and `.claude.json` are shared and stay visible. |
| Pi | Hidden. |
| Codex | Visible: Codex files conversations by date and keeps history in shared databases. |
| Antigravity | Visible: conversations share one profile. |
| Cursor | Visible: conversations share one home. |

A harness home also holds settings and hooks that other agents on the account
load, so a sandboxed agent that must not influence them needs an account of its
own.

Cursor runs as its own user through its installed launcher, so sandboxed Cursor
agents need the launcher reinstalled from this version, and that user must be
able to read `adapters/sandbox-runtime`.

## How it fits together

A sandboxed agent always has a harness process of its own, whichever harness it
uses, under an adapter key whose identity is `sandbox:<account>:<session key>`.
Account holds, sign-ins and readiness are still decided on the account's own
adapter. Agents without a sandbox keep their adapter keys and launch commands.

`lib/tightbeam/sandbox.ex` checks the manifest and builds one JSON launch
description from the manifest, the session and what the harness declares through
`sandbox_needs/3`. The launch command puts `tightbeam sandbox-exec '<spec>' --`
in front of the harness binary, on whichever host the harness runs. There
`cli/src/sandbox/` checks the host, resolves the paths, writes the runtime's
settings outside the agent's reach and starts the harness inside. A new harness
implements `sandbox_needs/3` and needs nothing else here.

`[containment]` is a separate, older setting and does not affect this.
