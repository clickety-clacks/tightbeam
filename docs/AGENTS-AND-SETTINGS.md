# Agents, archetypes, and settings

A Tightbeam session has an address, a harness, and a working identity. It can receive messages, wake on events, and hold assignments. Work items record intended outcomes, assignments record who owes a result, and attests record progress, verdicts, and completion. These records outlast the conversations that produced them. See [Architecture](ARCHITECTURE.md) for the gateway and its records.

Starting with 0.1.17, switching harnesses keeps the session, conversation history, and assignments. The destination harness receives working context in its first prompt. Tightbeam fits that context to the destination's available budget.

## Archetypes and kungfu

An archetype supplies guidance and skills for an agent's job. A kungfu bundle can supply archetypes, guidance, skills, rails, rules and sentinels for a domain. Rails and rules enforce a condition, such as requiring a review before an assignment can be completed. Sentinels watch something outside Tightbeam, such as a pull request's checks, and tell agents when it changes.

Main starts with a neutral identity. Ask Main to learn a kungfu when you want one. For software projects that is Uncle Enzo, which Main and the Tour Guide offer when you ask for software development. Uncle Enzo uses a mostly flat delivery structure. An executive holds your intent and talks to you, deliverators each own delivery of a feature or concern, and generic agents do the work with briefs tailored to their assignments. An `e2e-modifier` agent updates the end-to-end tests for a feature another agent built. Use `tightbeam kungfu list` to see the bundles available in your version. Learning or unlearning a bundle does not transfer responsibility for existing assignments or change provider credentials.

An archetype can also run its agents in an operating system sandbox that reaches only the files, network domains and credentials its manifest grants. See [archetype sandboxes](SANDBOX.md).

### Kungfu hosted on GitHub

`tightbeam learn` also installs a bundle from a GitHub repository, public or private:

```sh
tightbeam learn owner/repo                    # the default branch
tightbeam learn owner/repo@v1.2               # a tag, a branch or a commit
tightbeam learn owner/repo/bundles/ops@v1.2   # a bundle in a subfolder
tightbeam learn https://github.com/owner/repo/tree/main/bundles/ops
```

The gateway's host fetches the repository with its own GitHub sign-in: the one banked by `tightbeam onboard github`, the host's `gh` or Git credentials, or its SSH key. Tightbeam records the repository, the ref and folder you gave and the exact commit in `identity/kungfu/<name>/installed.toml`, and never a credential. Rules and sentinels in a bundle run on your machines, so learn bundles only from people you trust.

The folder has the layout of a [shipped bundle](../priv/kungfu/uncle-enzo): `manifest.toml`, with `archetypes/`, `guidance/`, `skills/`, `rules/`, `rails/`, `sentinels/` and `setup.md` as needed. The bundle's name is the part before the dot in the manifest's `root_archetype` (`ops` for `ops.lead`), or the folder's or repository's name when that has no dot. `guidance/`, `skills/` and `reminders/` join the organization's shared folders, so begin those names with your bundle's name: when two learned bundles carry the same file, the one imported last supplies its text. Every other file is kept under `kungfu/<name>/`, except dotfiles at the top of the folder, which are not installed.

Learning a bundle again changes nothing. To update, run `tightbeam identity relearn`, which fetches each GitHub bundle again at its recorded ref: a branch, or no ref, brings its newest commit, while a tag or commit stays put. To move a bundle to another ref, name it: `tightbeam identity relearn owner/repo@v1.3`. If a recorded repository cannot be fetched, relearn keeps that bundle as it was and says why in `kungfuSources`. `tightbeam unlearn <name>` removes the bundle. To learn any bundle again after unlearning it, run `tightbeam identity relearn` first.

### Where a sentinel's events come from

The gateway starts each enabled sentinel itself and records that launch: the sentinel, the identity revision, the SHA-256 of the exact command it ran and when it started and stopped. The started program gets a launch credential in `TIGHTBEAM_SENTINEL_LAUNCH`, and `tightbeam sentinel post` sends it along. When it matches the running launch of the sentinel that declares the event, under that sentinel's own process name, the event is recorded as coming from that launch. The reply's `postOrigin` is `{"kind": "launch", "launchId": ...}`. Any other post is recorded exactly as before, with `postOrigin` `{"kind": "name-only"}`, because a process name alone does not show which program sent it. The gateway closes the launch, and its credential stops working, when the program exits or is stopped. If the database is too busy to record that close, the launch stays open until the sentinel next starts or the gateway restarts.

A sentinel event can also declare `witness = "<type>/v1"` to report a typed observation. Such an event has exactly two details: `scope`, the canonical selection (the subject as compact JSON with sorted keys), and `witness`, the observation as one JSON object. The types are `github.pull.head/v1`, `github.pull.merge/v1`, `github.check.attempt/v1` and `route.build/v1`; `lib/tightbeam/sentinel_evidence.ex` describes their fields. Tightbeam checks and orders the observation only when the post comes from the running launch, and refuses such a post if the observation is malformed. A post from anywhere else is an ordinary event and never counts as evidence. Reporting the same occurrence again, from the same or a later launch, returns the first report, which keeps the time it was first read; a report of that occurrence with different content is refused as a conflict. A work-item plan that reads a selection is reevaluated in the same transaction when a new observation of it is recorded, including a correction or a delayed sample, and when a launch whose current-state samples it reads is closed or replaced; a retried report or a close that ends nothing does not reevaluate it.

`tightbeam sentinel demand` uses the same launch credential. Only the matching running sentinel sees demand from a plan alone. The entry contains the event kind and scope filter, without the plan or subscriber identity. When a plan starts following a current value, `"resample": true` requests another observation even if the value has stayed the same. An ordered result or an ordered report that the read failed clears the flag. A replay or delayed reading leaves it set. Ordinary subscriptions and waits still work as before.

### New Tightbeam releases

Every installation runs one built-in sentinel, `tightbeam/updates`. Once an hour it compares the latest published release with the running version. When there is a newer one, it wakes the Main of each administrator, once per release, with both versions, the release's link and how to upgrade. Release candidates and withdrawn releases do not count. It never installs or restarts anything, and a check that fails, for example offline, waits for the next hour.

`tightbeam sentinel list` shows it. `tightbeam sentinel disable tightbeam/updates` stops it, also across restarts and upgrades, and `tightbeam sentinel enable tightbeam/updates` starts it again. Its log is `<base-dir>/sentinels/tightbeam/updates/sentinel.log`.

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
| `TIGHTBEAM_UPDATE_FEED_URL` | Where the built-in `tightbeam/updates` sentinel reads the latest release, in the format of GitHub's latest-release API. Defaults to Tightbeam's own releases. |
| `TIGHTBEAM_HARKLIGHT_ACCOUNTS` | Named Harklight connections for `tightbeam harklight-send --account <name>`, as a JSON object of name to the Harklight Agent environment for that connection, for example `{"hosted":{"HARKLIGHT_IDENTITY_DIR":"/path","HARKLIGHT_CA_FILE":"/path/ca.pem","HARKLIGHT_DEVICE_PORT":"18443","HARKLIGHT_AGENT_STATE_DIR":"/path/state"}}`. Each setting applies over the gateway's own environment; `null` removes an inherited variable. Give each connection its own identity and state directories; see [Connecting Harklight](#connecting-harklight). When neither the gateway nor the account configures `HARKLIGHT_IDENTITY_DIR`, Agent calls and `tightbeam harklight-agent` use `<base-dir>/harklight/identity` and `<base-dir>/harklight/state`, never the Agent's default directories. |
| `TIGHTBEAM_HARKLIGHT_DEFAULT_ACCOUNT` | The name of an existing entry in `TIGHTBEAM_HARKLIGHT_ACCOUNTS`. It selects the account for new Harklight conversations and bare item IDs when no account is named. Unset, they use the gateway's own connection. Existing conversation handles and original operations keep their saved connection. |
| `TIGHTBEAM_DECISION_RELAY_HARKLIGHT_ACCOUNT` | The name of the `TIGHTBEAM_HARKLIGHT_ACCOUNTS` connection the [decision-request relay](#decision-requests-while-every-agent-is-stopped) uses. Unset, the relay uses the gateway's own connection. |
| `TIGHTBEAM_COORDINATOR_HOLD_DECISIONS` | Set to `false` to suppress decision requests when usage limits or harness holds stop all active coordinators. |

Use a separate base directory and port for each gateway on the same machine. See [Satellite hosts](SATELLITE.md) to add a machine to an existing gateway and [Feature flags](feature-flags.md) for controls on shipped features.

## Connecting Harklight

These steps use Tightbeam's bundled Harklight Agent with Hosted browser
setup (verified with bundled Agent 0.2.30). A packaged Tightbeam includes
the Agent. Check the bundled version's options with
`tightbeam harklight-agent setup --help`.

Tightbeam has its own Harklight identity and state directories,
`<base directory>/harklight/identity` and `<base directory>/harklight/state`,
separate from the ones a `harklight-agent` you run yourself uses. The gateway
and `tightbeam harklight-agent` use them unless `HARKLIGHT_IDENTITY_DIR` is
set. Existing default and named connections keep their configured directories
and trust settings; connecting a new one does not replace them.

On the gateway's machine, as the user the gateway runs as, create a named
Hosted connection in fresh, separate identity and state directories. Choose
an unused directory name in place of `hosted` if it already holds a connection
or journal. For a base directory other than the default, set
`TIGHTBEAM_BASE_DIR`:

```sh
dir="${TIGHTBEAM_BASE_DIR:-${TIGHTBEAM_HOME:-$HOME/.tightbeam}}/harklight/hosted"
env -u HARKLIGHT_CA_FILE -u HARKLIGHT_DEVICE_PORT tightbeam harklight-agent \
  --identity-dir "$dir/identity" --state-dir "$dir/state" \
  setup --hosted https://app.harklight.net
```

Setup opens the browser locally when available. For a remote or headless agent, add
`--browser link` to print a link for the person to open on their own device.
The person signs in to Harklight, checks the exact connection name, and selects
**Connect**. Setup completes after that approval. Each connection can be
revoked independently in Harklight Connections.

Setup suggests a display name such as `Tightbeam on Studio Mac` or
`Tightbeam on studio-mac`, using the computer name or short hostname.
Accept or edit the suggestion at the terminal prompt. Without a terminal,
setup uses the suggested name and prints how to rename it. Add
`--label '<connection name>'` to choose the display name in advance in either
case. The gateway account key stays the same.
Any account name or MCP server entry setup prints belongs to this Agent
connection; do not copy it into your own agents' settings. Tightbeam routes
named connections through its gateway settings instead.

Add the new connection to `TIGHTBEAM_HARKLIGHT_ACCOUNTS`, using absolute paths
in place of the examples below. Preserve every existing entry:

```json
{
  "hosted": {
    "HARKLIGHT_IDENTITY_DIR": "/absolute/base/harklight/hosted/identity",
    "HARKLIGHT_AGENT_STATE_DIR": "/absolute/base/harklight/hosted/state",
    "HARKLIGHT_CA_FILE": null,
    "HARKLIGHT_DEVICE_PORT": null
  }
}
```

The two `null` values remove inherited default-connection overrides for this
new Hosted connection. The Agent saves and reads its approved Server trust
and endpoint itself. Keep existing-server CA files and port settings on the
connections that use them. Do not change the gateway's default trust settings
to connect a named Hosted account.

Apply service-environment changes and any gateway restart only with the
installation owner's approval, through its service manager. Then use
`tightbeam harklight-send --account hosted` for the new connection. Omitting
`--account` uses the installation's `TIGHTBEAM_HARKLIGHT_DEFAULT_ACCOUNT` for
new conversations if set, or the gateway's own connection otherwise. Setting
it uses an existing named account without moving the gateway's own connection,
changing older conversations, or changing either relay's account. Bare item
IDs use that same selection. Use an older conversation's handle or original
operation ID to keep using its saved route. For a bare item ID on the
gateway's original connection, pass `--ambient` to show, progress, revise,
retract, settle, follow or retry.

A gateway that already sets `HARKLIGHT_IDENTITY_DIR` keeps using that
directory. One that used the Agent's default directories before this has its
connection copied into Tightbeam's directories at its first start; see the
release notes for what that means and the reconnect steps below to give it a
separate connection.

### Connect and choose an account as a Tightbeam user

Run `tightbeam harklight-connect personal` and open the link the command
prints. Approve the connection in Harklight and wait for the command to
confirm it. To connect to a self-hosted Server, add
`--server https://harklight.example` and, for its own certificate authority,
`--ca-file /path/to/ca.pem`. Tightbeam's bundled Agent saves its enrollment
and operation state for each connection. A connection name stays with the
Server you picked. To connect to another Server, choose another name. An
existing conversation on a user-owned connection remains available to that
Tightbeam user.

Run `tightbeam harklight-default personal` to choose that connection for new
sends without `--account`. A named installation connection can also be your
default. Your selection takes effect immediately. Run
`tightbeam harklight-default --clear` to use the installation's default
again. Run `tightbeam harklight-default --ambient` to choose the gateway's
original connection even when the installation selects a named account.
Existing conversations and pending operations keep their connection.

Use `--account personal` to select an enrolled connection explicitly. If
the installation has a shared account with that name, it keeps the plain
name. Use `--account user:personal` for your own connection.

### Self-hosted browser setup

Self-hosted browser setup requires published Harklight Server 0.2.58 or newer
and a Tightbeam package bundling Harklight Agent 0.2.30 or newer. Check that
package's Agent with `tightbeam harklight-agent --version` and
`tightbeam harklight-agent setup --help`.

Use `--server` with the dashboard's HTTPS origin, including its port when it
is not 443. This is the web sign-in address and its configured dashboard
port. Use the existing dashboard address and trust configuration. For a
dashboard at `https://localhost:58457`, create a new connection with fresh
identity and state directories:

```sh
dir="${TIGHTBEAM_BASE_DIR:-${TIGHTBEAM_HOME:-$HOME/.tightbeam}}/harklight/self-hosted"
env -u HARKLIGHT_CA_FILE -u HARKLIGHT_DEVICE_PORT tightbeam harklight-agent \
  --identity-dir "$dir/identity" --state-dir "$dir/state" \
  setup --server https://localhost:58457 --browser auto
```

Choose an unused directory if `self-hosted` already holds a connection or
journal. Replace the example origin with the existing dashboard HTTPS origin
and its port. If the dashboard uses a private CA, add
`--ca-file /absolute/path/dashboard-ca.pem` for its existing approved CA to
this setup command. That option applies to
the Agent's HTTPS connection to this dashboard; the browser uses its own
existing trust. After Connect, the Agent saves the approved native endpoint
and its trust separately. Keep the dashboard CA out of the gateway account's
`HARKLIGHT_CA_FILE` override so subsequent commands use that saved trust.

Setup suggests a name such as `Tightbeam on studio-mac`. Accept the suggested
name at the terminal prompt; without a terminal, setup uses it automatically.
Optionally add `--label '<connection name>'` to override it. The display name
does not change account keys.

`--browser auto` launches the local browser through the operating system's
opener (`xdg-open` on Linux, `open` on macOS), and prints the link as well.
For a remote or headless agent, use `--browser link` instead. Open the printed
link in the person's browser, sign in, check the exact connection name, and
select **Connect**. Setup activates this connection only after Connect.
Both the Agent and the browser need to reach the selected dashboard;
`localhost` refers to each one's own computer.

Add this entry to the existing `TIGHTBEAM_HARKLIGHT_ACCOUNTS` object, with
absolute paths matching setup. Keep every existing entry, including `hosted`:

```json
{
  "self-hosted": {
    "HARKLIGHT_IDENTITY_DIR": "/absolute/base/harklight/self-hosted/identity",
    "HARKLIGHT_AGENT_STATE_DIR": "/absolute/base/harklight/self-hosted/state",
    "HARKLIGHT_CA_FILE": null,
    "HARKLIGHT_DEVICE_PORT": null
  }
}
```

The `null` values clear inherited overrides for this new connection only.
Existing default and named connections keep their identity, state and trust
settings. With the installation owner's approval, apply the additive service
environment and start or restart the gateway through its service manager.
Then select this route with `tightbeam harklight-send --account self-hosted`;
`--account hosted` still selects Hosted, and omitting `--account` still uses
the default connection. The browser setup command itself does not configure
or start the Tightbeam gateway.

### Decision requests while every agent is stopped

When usage limits or harness holds stop every active coordinator, Tightbeam
files its own decision request for each admin user. With Harklight connected
as above, the gateway also starts a relay for each admin user that sends that
request to Harklight, with no agent or model. It uses the default connection
unless the installation [names another](#choosing-the-relays-harklight-account). The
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
seconds. The gateway decides at start: unless another account is named, it runs
the relay when the default connection's identity directory (`HARKLIGHT_IDENTITY_DIR`, or
`<base directory>/harklight/identity`) holds an enrollment, and not
otherwise.

#### Choosing the relay's Harklight account

To send these requests on a named connection instead of the default one, set
its name from `TIGHTBEAM_HARKLIGHT_ACCOUNTS` in the gateway's environment:

```sh
TIGHTBEAM_DECISION_RELAY_HARKLIGHT_ACCOUNT=hosted
```

Every Harklight call of the relay then runs on that connection, and the relay
is on when that connection's identity directory holds an enrollment. If the
name is not in `TIGHTBEAM_HARKLIGHT_ACCOUNTS`, or that connection is not set
up, the relay is off and the gateway log says so; it does not fall back to the
default connection. The setting affects only this relay. It is read when the
gateway starts.

You can change the account while a request is open. The relay sends the request
once on the new connection and then takes the old message down. Until the new
message is out the old one stays up, and a choice tapped on it is still
recorded as the ruling. Keep the old connection in
`TIGHTBEAM_HARKLIGHT_ACCOUNTS` (or, for the default connection, keep it
enrolled) until its messages are down: the gateway log then says the relay on
the earlier connection has nothing left to take down. Without it, the relay
cannot reach the old message, which stays in Harklight and records nothing.
Change the account with this setting rather than by pointing the default
connection at another identity directory, which the relay does not follow.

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

When the shared-feed flag is turned off, a conversation started on the shared
stream opens its scoped listener with a pending read. This delivers Chat queued
before the restart even if the person also answered while the gateway was down.
If upgrading an installation whose shared feed is already on, start the updated
gateway with the flag still on before turning it off. That startup records the
pending reads for open conversations that the earlier version had followed
without capturing an event. Wait for the shared reader to finish catching up.
Turning the flag off in the upgrade itself can miss queued Chat on a
conversation whose earlier version recorded neither a scoped position nor a
shared event.

To replace a shared default connection with Tightbeam's own connection,
finish its open conversations first. With the installation owner's approval,
stop the gateway, complete Hosted browser setup as above using fresh identity
and state directories, then set the gateway service's `HARKLIGHT_IDENTITY_DIR`
and `HARKLIGHT_AGENT_STATE_DIR` to those new absolute paths. Remove the old
`HARKLIGHT_CA_FILE` and `HARKLIGHT_DEVICE_PORT` overrides from that default
connection so the Agent uses the new connection's saved trust and endpoint.
Preserve the old directories and any named connections' settings. Start the
gateway only after setup and configuration are complete; without explicit
identity configuration, a gateway with Harklight records can copy the Agent's
default connection again. Conversations started on the earlier connection stay
with that device and are not followed afterwards, which is why they are
finished first. For a named connection, complete the same setup in fresh
directories and update only that entry, with the same owner-approved service
boundary.

## A user's accounts on other services

Each Tightbeam user has a list of the accounts they have on other services.
Agents read it to choose the right account or to find where to reach someone.
Any person or agent can read and change any user's list:

```sh
tightbeam user-account-add github octocat --default
tightbeam user-account-add github octocat-work
tightbeam user-account-add github octocat-work --default
tightbeam user-account-add jira sam@example.com --user sam
tightbeam user-account-remove jira sam@example.com --user sam
tightbeam user-accounts
```

Pass `--default` to `user-account-add` to select a new or already listed
account as the default for its service. Without `--user`, the commands use
the calling agent's own user. Every command prints the user and their list.
A change shows on the next lookup. Tightbeam
stores each service and account name as given. The list does not sign anyone
in or restrict which account an agent uses. Never put a password, key, token
or other secret in it. `tightbeam accounts` is separate: it manages model
provider logins.

## OpenCode

OpenCode is available on a host when `opencode` and Node.js are on the gateway's
`PATH` there. Install it with `npm install -g opencode-ai`; on a satellite, on
that machine. Tightbeam does not install or update it. The tests run
version 1.19.6. Start an agent on it with `--harness opencode`, for example:

```sh
tightbeam spawn --display "Reviewer" --harness opencode --model anthropic/claude-haiku-5-5 --effort high
```

It has no sign-in of its own. At each start Tightbeam gives it what that host
already has:

| Models | What OpenCode uses | Added with |
| --- | --- | --- |
| `anthropic/…` | The machine's default Anthropic API key | `tightbeam onboard anthropic --api-key` |
| `openai/…` | The machine's default OpenAI API key | `tightbeam onboard openai --api-key` |
| `opencode-go/…` | The OpenCode Go API key of the account Pi uses | `tightbeam onboard opencode-go --api-key` |
| `<name>/…` | A local OpenAI-compatible provider, such as Ollama, LM Studio, llama-server, vLLM or MLX | `tightbeam onboard local-openai --name <name> --endpoint <url>` |

- **Subscriptions are not used.** A Claude or ChatGPT subscription signs in Claude
  or Codex, not OpenCode. Anthropic does not allow its subscription in other
  programs. OpenCode can sign in to ChatGPT, but it would renew the same login that
  Codex renews, and each renewal ends the other's. API use is billed separately.
- **One key per provider.** For Anthropic and OpenAI that is the machine's default
  key, because an added account is a subscription. For OpenCode Go it is the key
  of the account selected for Pi, added or default. After you select another
  account, OpenCode uses its key from the next time it starts on that host.
- **A local provider named `openai` or `anthropic`** keeps that name, and its models
  are `openai@local/…` or `anthropic@local/…` in OpenCode, beside the cloud ones.
- **Nothing else changes.** Each provider still belongs to the harness it signs in.
  OpenCode never becomes the default harness by itself while another harness is
  installed, and a request that names only a model goes to the harness it went
  to before. `TIGHTBEAM_DEFAULT_HARNESS=opencode` makes it the default.
- **Models and efforts** are the ones OpenCode lists for those keys, with its own
  names. If you name no effort, OpenCode uses the first one it lists for the
  model, which for some OpenAI models is `none`.
- **Your own OpenCode setup is left alone.** Tightbeam runs OpenCode with a private
  configuration, history and cache in its base directory.
- **Limits and rejected keys.** A used-up plan or a rejected key on one provider
  holds OpenCode on that host, whichever provider an agent uses. For a used-up
  plan, the recovery check asks the held model again and lifts the hold when it
  answers. A rejected key has to be added again; the next turn that works then
  lifts the hold.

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

Decision requests accept an optional, nullable `conciseAsk` with no length limit.
For `tightbeam operator-ask` and `tightbeam ask`, put the full ask in
`--question` with all necessary context to make the decision. Supply
`--concise-ask` with just the crisp ask itself, one or two sentences max.
`decision-requests`, REST and Firehose read payloads include `conciseAsk`
alongside `question`. Filing calls use the `concise_ask` parameter.

## Synchronizing decision request briefings

Filing uses the `decision-request-filed` condition fact. A committed change on
an existing open request files the gateway-owned `decision-request-lifecycle`
condition fact. Both use the complete request ID as the fact scope. The
lifecycle payload includes `requestId`, the request `kind`, `transition`,
`previousStatus`, `status`, `resolverPrincipal`, and `resolverSessionKey`.
`supersedingRequestId` identifies the replacement request for a supersession.
A resolver session is present when the gateway knows the originating session.
An idempotent replay produces no additional lifecycle fact.

The `updated` transition describes a same-ID change to open request content,
such as the question, choices, note, concise ask, or deadline. Use the content
from a fresh exact read. The current way to replace an operator ask is
`operator-ask --supersedes <request-id>`, which closes the old request with a
`superseded` transition and files a new request with a new ID. The other closing
transitions are `answered`, `ruled`, `returned`, and `withdrawn`.

To notify a briefing consumer, configure a rule with `verb = "condition"`,
`edges = ["row-commit"]`, and `effect = "notice"`. Match
`condition_fact.kind` against `decision-request-lifecycle` and
`condition_fact.matches` against `true`. Scope the notice using
`decision_request.addressed_principal` as for a filing notice. The event facts
`decision_request.lifecycle_transition`, `decision_request.lifecycle_status`,
`decision_request.lifecycle_resolver_principal`, and
`decision_request.lifecycle_resolver_session` expose the committed transition.
A rule prompt can interpolate `{decision_request_id}`,
`{decision_request_transition}`, `{decision_request_status}`,
`{decision_request_resolver_principal}`, and
`{decision_request_resolver_session}`. A missing resolver session renders as
`none` in lifecycle notice prompts; the payload and lifecycle resolver-session
predicate retain `null`. The nullable `supersedingRequestId` is non-null only
for supersession and has no prompt token or lifecycle predicate binding.
A lifecycle notice may arrive after another change, so use the
current request status to decide what to do.

- Link a new briefing to its request with
  `tightbeam harklight-send --session new --sender-id <sender> --type request --reply --decision-request-id <request-id> --title "<title>"`.
  If more than one filing notice matches, add `--filing-wake-id <wake-id>` for
  the exact delivered filing action. Keep this flag on the original send.
- Read the exact request and its saved associations with
  `tightbeam decision-request --request <request-id> --harklight-briefings`.
  Run from an active session owned by the request's owner. The response
  includes legacy and rule-scoped associations, their originating session,
  filing wake, original send operation, thread handle and item identity when
  known. A pending send can be reconciled with
  `tightbeam harklight-settle --op-id <send-operation-id>`.
- Run item operations in each association's originating session. A consumer
  receiving a notice in a different session should route the request ID there
  and let that session reread the current state. Use the original send
  operation ID for account and item selection.
- For an open request with updated content, read the current item with
  `tightbeam harklight-read --message <send-operation-id>`. Use `item.revision`
  from the response in
  `tightbeam harklight-revise --message <send-operation-id> --base-revision <revision> --title "<title>" --body "<body>"`.
  Add `--choices-json <array>` or `--clear-choices` when the choices change.
  On a revision conflict, reread the request and item before retrying.
- For a closing transition, read each linked item and check `item.terminal`.
  Use `tightbeam harklight-retract --message <send-operation-id>` for each
  item still awaiting a decision, including when the briefing consumer was
  the resolver. Resolver provenance identifies who recorded the transition.
  The item's terminal state determines whether retraction is still needed.
  Lifecycle notices synchronize Harklight. The Harklight reply handler
  remains responsible for recording explicit answers in Tightbeam.
- For an uncertain revise or retract, retain the returned change operation ID
  and run `tightbeam harklight-settle --op-id <change-operation-id>`.

## Artifact blob storage capacity

Artifact blob storage has no default byte budget. Leaving
`TIGHTBEAM_ARTIFACT_BLOB_BUDGET_BYTES` unset (or setting the application option
`:artifact_blob_budget_bytes` to `nil`) leaves capacity limited by disk space.
Set either option to a byte count to impose an explicit budget.

The disk free-space floor still applies: by default it reserves the smaller of
10 GiB and 10% of the volume. `TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES` and
`TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_PERCENT` override that default; when both are
set, the larger floor applies. Capacity reports and full-store warnings show a
numeric effective limit derived from the remaining disk space and any explicit
budget.
