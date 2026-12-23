# Archetype sandboxes

An archetype can run its agents inside an operating system sandbox. The
manifest's `[sandbox]` table says which files, network domains and credentials
the agent may use. Everything it does not grant is out of reach for the harness
and every program the harness starts.

The feature is off by default. Start the gateway with
`TIGHTBEAM_ARCHETYPE_SANDBOX=true` to use it. While it is off, publishing a
manifest with `[sandbox]` is refused, and an agent whose archetype already has
one does not start.

Sandboxes work on Linux. On macOS an agent of a sandboxed archetype is refused.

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
  in it. That includes sockets: an agent that can read a service's socket can
  talk to the service, which runs outside the sandbox. `files.deny` takes a path back out of a grant.
- Paths are absolute, start with `~/` (the home of the user the harness runs
  as), or are relative to the agent's workdir. There are no globs.
- A granted path that does not exist on the host at launch is skipped, with a
  line in the harness's error log. So is a `deny` path, which then hides nothing.
- Links you make outside the folders an agent can write work as usual. A link
  inside one could be the agent's own, so a grant that leads through it is
  skipped too.
- Do not let one archetype write a folder that another may only read part of. The
  first can put a link there, and the other's next launch grants what it names.
- Think before granting `write` on a folder that programs outside the sandbox run
  from or read settings in, such as a folder on your `PATH`.
- `network.domains` takes `host`, `*.host` and `host:port`.
  A name that leads to the harness's own host works only if that address is listed
  as well, such as `127.0.0.1:8443`.
- `credentials.env` passes named environment variables of the harness process
  through. `credentials.files` grants reading of named files.

A change takes effect when the agent's harness next starts. Publishing a
manifest that adds or removes `[sandbox]` moves the archetype's agents in or out
at their next turn. Claude and Pi agents keep their conversations. Codex,
Antigravity and Cursor agents start a fresh one each way.

## What a sandboxed agent has without any grant

- **Files.** It reads the operating system and its toolchain (`/usr`, `/bin`,
  `/sbin`, `/lib*`, `/etc`, `/nix/store`), Node, the harness and the Tightbeam
  CLI. It reads and writes its own workdir, a harness home of its own, a private
  temporary directory and its own conversations. The user's home,
  the account's shared harness home, other agents' workdirs, `/run`, `/var` and
  the host's `/tmp` are hidden. The one exception is `/tmp/claude`, where other
  users of the sandbox runtime keep temporary files: a sandboxed agent on Linux
  can read it if it exists.
- **Network.** It reaches the Tightbeam gateway and the endpoints its harness
  needs. Programs reach them through a proxy named in `HTTP_PROXY` and
  `HTTPS_PROXY`. There is no other network and no name lookup, so a program that
  ignores those variables cannot connect. The exception is a granted port on the
  host's own loopback, such as `127.0.0.1:11434` for a local model: it answers at
  the same address inside. The agent's own servers on loopback work as usual.
- **Processes.** It sees only its own processes. Shared memory segments and the
  kernel's session keyring are not separated from those of the user the harness
  runs as.
- **Environment.** It gets `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, the
  language, time zone and terminal variables, what Tightbeam sets, and what the
  harness declares.

A harness configured with an endpoint of its own, such as a custom Codex model
provider or an `ANTHROPIC_BASE_URL` in the gateway's environment, needs that
domain in `network.domains` and any variable it reads in `credentials.env`.

A GitHub sign-in made with `tightbeam onboard github` is not included. To let an
archetype use it, add this, with your own base directory if you moved it:

```toml
[sandbox.network]
domains = ["github.com", "api.github.com"]

[sandbox.credentials]
files = ["~/.tightbeam/auth/github/gh"]
```

## What the host needs

- bubblewrap (`bwrap`) 0.8 or newer and not setuid, `socat` and `bash`, from the
  system package manager, on the `PATH` the harness runs with.
- Permission for an ordinary user to create a sandbox. Some distributions
  restrict user namespaces, and some of those allow them for `bwrap` alone.
- Node.js 22.12 or newer.

Tightbeam installs the pinned
[sandbox runtime](https://github.com/anthropics/sandbox-runtime)
itself, in `adapters/sandbox-runtime` in the host's base directory, the first
time a sandboxed agent starts there.

The host is checked at every launch, in place, as the user the harness runs as.
If anything is missing, or a trial sandbox does not start, the agent does not
start and the error names what is missing. It never runs without its sandbox.

## Agents that share an account

Agents without a sandbox share their account's harness home, with its settings,
hooks, skills and tool servers. A sandboxed agent has a private home instead, in
`sandboxes/<session>/home/<harness>` in the base directory, so it can change none of
those. Tightbeam makes the home afresh at every launch with the account's
sign-in, Tightbeam's own hooks and skills, and for Codex, Pi and Antigravity a
copy of the account's settings file. Anything else you added to the account's
home, such as your own hooks or skills, is not there.

A sign-in the harness renews is kept in step while the agent runs: Claude, Codex
and Antigravity. A renewal inside reaches the account's own file, but only the
token values do. An agent can therefore read its account's sign-in, and could
write tokens that do not work or belong to another account, for every agent on
the account. Pi's sign-in and Cursor's key are never written back.

A sandboxed agent sees none of the account's other conversations, and keeps its own
when it restarts:

| Harness | Where a sandboxed agent's conversations are | On entering or leaving a sandbox |
| --- | --- | --- |
| Claude, Pi | In the account's folder, with only its own visible | It keeps its conversation. |
| Codex, Antigravity, Cursor | In its private home | It starts a fresh one. |

When the agent retires, its conversations move into its
workspace archive like any other agent's, and then its private home is removed.

Tightbeam writes a few files of its own in an agent's workdir, such as its session
file. It first removes a link the agent left on the way to them; an agent that puts
one there in the instant between can make one of those files land elsewhere.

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
`sandbox_needs/3` and `sandbox_home/2`. The launch command puts
`tightbeam sandbox-exec '<spec>' --` in front of the harness binary, on whichever
host the harness runs. There
`cli/src/sandbox/` checks the host, resolves the paths, writes the runtime's
settings outside the agent's reach and starts the harness inside. A new harness
implements those two and needs nothing else here.

Tightbeam remembers in `sandboxes/archetypes` which archetypes were sandboxed. If
the manifest of one is renamed, removed or refused, its agents do not start until
a usable manifest has that name again. A sandbox that does not start is that
agent's failure alone: it never marks the harness or the account unhealthy.

Inside a sandbox `TIGHTBEAM_SANDBOX` is `1`.

`[containment]` is a separate, older setting and does not affect this.
