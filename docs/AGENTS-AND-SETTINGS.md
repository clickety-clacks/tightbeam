# Agents, archetypes, and settings

A Tightbeam session has an address, a harness, and a working identity. It can receive messages, wake on events, and hold assignments. Work items record intended outcomes, assignments record who owes a result, and attests record progress, verdicts, and completion. These records outlast the conversations that produced them. See [Architecture](ARCHITECTURE.md) for the gateway and its records.

Starting with 0.1.17, switching harnesses keeps the session, conversation history, and assignments. The destination harness receives working context in its first prompt. Tightbeam fits that context to the destination's available budget.

## Archetypes and kungfu

An archetype supplies guidance and skills for an agent's job. A kungfu bundle can supply archetypes, guidance, skills, and rails for a domain. Rails enforce a condition, such as requiring a review before an assignment can be completed.

Main starts with a neutral identity. We recommend Uncle Enzo, the primary shipped kungfu. Ask Main to learn Uncle Enzo after setup. It uses a mostly flat delivery structure. An executive holds your intent and talks to you, deliverators each own delivery of a feature or concern, and generic agents do the work with briefs tailored to their assignments. Use `tightbeam kungfu list` to see the bundles available in your version. Learning or unlearning a bundle does not transfer responsibility for existing assignments or change provider credentials.

## Models and gateway settings

Configure model, effort, and context window as separate fields. The model and any chosen effort or context tier must be available for the selected harness. Provider credentials are managed by Tightbeam. See [Onboarding](ONBOARDING.md) for adding a provider credential after installation.

| Setting | Meaning |
| --- | --- |
| `TIGHTBEAM_BASE_DIR` | The gateway's state directory, including its database, identity, harness homes, and work directories. Falls back to `TIGHTBEAM_HOME`, then `~/.tightbeam`. |
| `TIGHTBEAM_LOCAL_HOST_NAME` | The name used in the harness homes tree. It defaults to the OS hostname. Use a stable name where the OS hostname can change so the gateway can locate existing homes. |
| `TIGHTBEAM_PORT` | The gateway's listening port. The CLI discovers the gateway through `gateway.json` in the base directory. |
| `TIGHTBEAM_ADVERTISED_URL` | The address clients are told to connect to. |
| `TIGHTBEAM_DEFAULT_MODEL` | The default model for new sessions. Use a model available in the default harness. |
| `TIGHTBEAM_DEFAULT_EFFORT` | The default reasoning effort for models with effort tiers. |
| `TIGHTBEAM_DEFAULT_CONTEXT` | The default context-window variant where the model offers a choice. |
| `TIGHTBEAM_HARKLIGHT_ACCOUNTS` | Named Harklight connections for `tightbeam harklight-send --account <name>`, as a JSON object of name to the Harklight Agent environment for that connection, for example `{"hosted":{"HARKLIGHT_IDENTITY_DIR":"/path","HARKLIGHT_CA_FILE":"/path/ca.pem","HARKLIGHT_DEVICE_PORT":"18443","HARKLIGHT_AGENT_STATE_DIR":"/path/state"}}`. Each setting applies over the gateway's own environment, which stays the default connection; `null` removes an inherited variable. Give each connection its own identity and state directories; see [Connecting Harklight](#connecting-harklight). When neither the gateway nor the account configures `HARKLIGHT_IDENTITY_DIR`, Agent calls and `tightbeam harklight-agent` use `<base-dir>/harklight/identity` and `<base-dir>/harklight/state`, never the Agent's default directories. |
| `TIGHTBEAM_COORDINATOR_HOLD_DECISIONS` | Set to `false` to suppress decision requests when usage limits or harness holds stop all active coordinators. |

Use a separate base directory and port for each gateway on the same machine. See [Satellite hosts](SATELLITE.md) to add a machine to an existing gateway and [Feature flags](feature-flags.md) for controls on shipped features.

## Connecting Harklight

These steps need a release whose package includes the Harklight Agent. On
0.1.17+7322 and earlier, follow
[the earlier version of this section](https://github.com/clickety-clacks/tightbeam/blob/bb886865f60ab788ee64787756bf2ec92c69cbab/docs/AGENTS-AND-SETTINGS.md#connecting-harklight)
with a separately installed `harklight-agent`, add the `--label` and heed the
note about its output below, and put its three variables in the service
environment in the same way. A later upgrade keeps the directories you set.

Tightbeam has its own Harklight identity and state directories,
`<base directory>/harklight/identity` and `<base directory>/harklight/state`,
separate from the ones a `harklight-agent` you run yourself uses. The gateway
and `tightbeam harklight-agent` use them unless `HARKLIGHT_IDENTITY_DIR` is
set. A packaged Tightbeam includes the Agent, so there is nothing else to
install.

On the gateway's machine, as the user the gateway runs as, connect with the
full invitation link. For a base directory other than the default, set
`TIGHTBEAM_BASE_DIR`:

```sh
env -u HARKLIGHT_CA_FILE -u HARKLIGHT_DEVICE_PORT \
  tightbeam harklight-agent setup --label 'Tightbeam on <computer>' \
  '<invitation link>'
```

Setup prints `Account name: default` and an MCP server entry for the
connection it just made. That connection is Tightbeam's: do not copy either one
into your own agents' settings.

Then set this in the gateway service's environment, with the full path written
out, and restart the gateway with its service manager:

```
HARKLIGHT_CA_FILE=<base directory>/harklight/identity/invitation-ca.pem
```

On Linux in quick mode, with the default base directory, this does both. If you
already have a `harklight.conf`, add the line to it instead:

```sh
mkdir -p ~/.config/systemd/user/tightbeam.service.d
printf '[Service]\nEnvironment="HARKLIGHT_CA_FILE=%s"\n' \
  "$HOME/.tightbeam/harklight/identity/invitation-ca.pem" \
  > ~/.config/systemd/user/tightbeam.service.d/harklight.conf
systemctl --user daemon-reload && systemctl --user restart tightbeam
```

For a connection you enrolled without an invitation, set `HARKLIGHT_CA_FILE`
to the CA file you enrolled with. Agent sessions the gateway starts on its own
machine inherit it.

A gateway that already sets `HARKLIGHT_IDENTITY_DIR` keeps using that
directory. One that used the Agent's default directories before this has its
connection copied into Tightbeam's directories at its first start; see the
release notes for what that means and how to connect it separately.

For a named connection in `TIGHTBEAM_HARKLIGHT_ACCOUNTS`, give it its own
directories and name them in that connection's settings:

```sh
dir="${TIGHTBEAM_BASE_DIR:-${TIGHTBEAM_HOME:-$HOME/.tightbeam}}/harklight/hosted"
env -u HARKLIGHT_CA_FILE -u HARKLIGHT_DEVICE_PORT tightbeam harklight-agent \
  --identity-dir "$dir/identity" --state-dir "$dir/state" \
  setup --label 'Tightbeam on <computer>' '<invitation link>'
```

Set `HARKLIGHT_CA_FILE` there too, and `"HARKLIGHT_DEVICE_PORT": null` so the
connection uses the port saved at setup and not the default connection's.

### Decision requests while every agent is stopped

When usage limits or harness holds stop every active coordinator, Tightbeam
files its own decision request for each admin user. With Harklight connected
as above, the gateway also starts a relay for each admin user that sends that
request to Harklight on the default connection, with no agent or model. The
message is a Harklight request whose choices are the decision request's exact
options. It says what it is and also gives the exact command to answer with,
for example:

```sh
tightbeam operator-rule <request id> --decision 'Capacity is restored, retry now' --as-user <user>
```

Waiting needs no answer. Tapping one of the choices in Harklight records that
choice as the ruling. The relay records it only when Harklight reports that a
person entered the answer (`answer_author` is `person`, which Harklight Server
0.2.54 and newer report) and the answer is exactly one of the choices. Each
choice's Harklight value is an id derived from the request, not its label, so
typing a choice's label is not taken as that choice. Harklight Server 0.2.56
and newer also report whether the answer was a tapped choice or written text
(`answer_input`), and the relay then records only a tapped choice. Servers
older than 0.2.56 do not record whether a choice was tapped or typed: there, a
written answer that is exactly a choice's hidden id, which Harklight never
shows, still counts as that choice. An answer entered by an agent, of unknown author, typed as text, or from an older
Server that does not report the author records nothing; the command still
applies. The relay rules with `--as-process decision-request-relay`, so
Tightbeam writes the rationale and attributes the ruling to that program on
the owner's behalf. Enabling the relay allowlists exactly that program. The
relay then reports `applied` to Harklight. If the request was already ruled or
withdrawn, it reports `refused` and changes nothing.

Each request is sent once, and its message is taken down when the request is
answered or withdrawn. The relay runs as its own process, `tightbeam
decision-relay`, reads Tightbeam as the admin user through the gateway's local
discovery, follows each sent request's Harklight conversation, and keeps its
state and its own Harklight Agent journal in `<base directory>/decision-relay/`.
The only change it makes in Tightbeam is that ruling, so its failure never
changes a decision request; the gateway logs it and starts it again after ten
seconds. The gateway decides at start: it runs the relay when the default
connection's identity directory (`HARKLIGHT_IDENTITY_DIR`, or
`<base directory>/harklight/identity`) holds an enrollment, and not
otherwise.

### One stream per connection

With `TIGHTBEAM_HARKLIGHT_SHARED_FEED=true` in the gateway's environment (the
`harklight_shared_feed` [feature flag](feature-flags.md), off by default, needs
Harklight Agent 0.2.22 or newer and Harklight Server 0.2.49 or newer), the
gateway follows each connection on one stream and hands every row to its
conversation itself. It no longer starts a Harklight Agent process per
conversation.

That stream hears every conversation of the Harklight account and tells the
Server which are Tightbeam's: it declares the sender IDs its conversations
were started under, and the Server marks delivered only those conversations.
A conversation another system started under a sender ID of its own, on the
same connection or another, is left waiting for that system's own reader. So:

- A sender ID the gateway uses must be used by nothing else on the Harklight
  account. Another gateway on the same account, a test one for example, needs
  sender IDs of its own.
- Start conversations under those sender IDs with `tightbeam harklight-send`,
  never by running the Agent yourself. A session that runs
  `tightbeam harklight-agent` itself with one of them gets its messages marked
  delivered with nobody receiving them, and can lose rows that were waiting
  for it to the stream's pending reads. The gateway does not follow such a
  conversation and sends no wakes for it.
- Nothing may read the gateway's connection without declaring its own sender
  IDs (`harklight-agent read` or `listen` without `--owner`): such a reader
  marks delivered what it reads, Tightbeam's conversations included, and what
  it read can be missing when the stream next reads what is waiting.

Tightbeam can also have a connection of its own. To set one up before turning
the setting on: finish open conversations, stop the gateway, move
`<base directory>/harklight/identity` aside (setup refuses an invitation where
an enrollment exists), run `tightbeam harklight-agent setup '<invitation
link>'` with a new invitation as above, then start the gateway. Do the setup
before starting it, or a gateway that has Harklight records copies the Agent's
default connection again. Conversations started on the earlier connection stay
with that device and are not followed afterwards, which is why they are
finished first. A named connection needs the same: its own enrollment, in its
own directories.

## Antigravity terminal commands

The Antigravity launch uses native review prompts with the vendor terminal sandbox disabled. For a permission request from the active session and workspace, Tightbeam runs the applicable Rails gates before using its shared ACP approval handler. This does not provide operating-system filesystem or network isolation.

The Tightbeam CLI discovers its session identity from the working directory and can discover its gateway through `gateway.json` under `TIGHTBEAM_BASE_DIR`. That directory normally lives outside the agent's workspace. CLI use from an agent shell also requires the executable on the session's path and access to the configured gateway.

## Working from outside Tightbeam

Tightbeam ships two skills for external agents. [tightbeam-cli](../priv/skills/tightbeam-cli/SKILL.md) is for an agent holding an assignment and a Tightbeam session credential in its worktree. [tightbeam-operator](../priv/skills/tightbeam-operator/SKILL.md) is for an agent acting on behalf of a user.

Run `tightbeam skill install` to install the versions carried by your CLI into
`~/.claude/skills` and `~/.codex/skills` (under `CLAUDE_CONFIG_DIR` and
`CODEX_HOME` when set), skipping a harness whose configuration directory
does not exist. Use `--skill <name>` to select a skill or `--dir <directory>`
to choose a destination.

To install by hand, copy the entire skill directory from the release you run.
Keep the directory name and `SKILL.md` filename unchanged. Start a fresh agent session
to discover the installed skills.
