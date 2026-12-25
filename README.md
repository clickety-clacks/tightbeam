# Tightbeam

Open source agent orchestration, with deterministic rules for non-deterministic agents.

Tightbeam is like a machined part for running models in their own harness and taking care of everything else they need to function as an organization. The native harnesses are already great at orchestrating subagents, so Tightbeam leaves that to them. You can install Tightbeam by pointing your coding agent at this README.

Just want to try it? [Use the quick install](#quick-install).

Both install paths support macOS on Apple silicon and Linux on x86-64. On Linux, the packaged CLI and gateway require glibc 2.36 or later. Harklight features that run the bundled Harklight Agent require glibc 2.39 or later. Have a supported harness CLI on your PATH. Use one install method. The npx command requires Node.js 24 or newer and `tar`, and runs setup for you. With Homebrew, run setup after installing the package.

## Quick install

Quick mode needs no root access. It runs locally for a single user and uses lighter isolation than full mode.

With npx:

```sh
npx tightbeam --mode quick
```

With Homebrew:

```sh
brew install clickety-clacks/tap/tightbeam
tightbeam setup --mode quick
```

Setup shows its plan, asks you to confirm it, and then asks you to sign in to your model provider. Tightbeam keeps its own sign-in, separate from any login your harness CLI already has. When setup finishes, it prints a link to Tightbeam Chat, which runs on that machine at `http://127.0.0.1:4178`. From a terminal on your desktop, it also opens Chat in your browser. If setup stops partway, run the same command again and it continues from where it stopped.

## Full install

Use full mode for a permanent installation. Switching from quick to full mode on the same release keeps your data. If you’re also updating to a newer release, [upgrade](#upgrade) before switching to full mode.

With npx:

```sh
npx tightbeam --mode full
```

With Homebrew:

```sh
brew install clickety-clacks/tap/tightbeam
tightbeam setup --mode full
```

Setup shows its plan and asks for confirmation before proceeding. If your coding agent is installing for you, stay available to confirm the plan and authorize administrator access when prompted. Signing in with a subscription needs a terminal: if your agent runs setup without one, run the same setup command again yourself in a terminal, or give setup an API key in `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`.

## Upgrade

One command upgrades an installation made by setup, in either mode. Use the one you installed with:

```sh
npx tightbeam@latest
```

```sh
brew upgrade tightbeam
```

It asks no setup questions and keeps your data. Tightbeam restarts during the upgrade, and if the new version does not start, the previous one comes back with its data. After `brew upgrade`, a quick installation upgrades itself in the background within a moment; for a full installation, run `tightbeam upgrade`, which may ask for your password. The [upgrade guide](docs/UPGRADE.md) has the details, including what to do once for an installation made before this command existed.

For releases without `tightbeam setup`, follow the [install instructions for your release](https://github.com/clickety-clacks/tightbeam/blob/v0.1.16%2B4304/README.md#from-a-release-package).

### Use the harnesses already installed

If you are an agent installing Tightbeam: by default, configure Tightbeam to use the harness CLIs that are already installed on this machine. Fall back to an adapter's bundled CLI only when no installed CLI exists. Bundled copies can lag behind standalone releases.

Run setup from a shell whose `PATH` contains the installed harness CLIs. Setup records that `PATH` and the variables below in the service configuration:

| Harness | How Tightbeam picks the CLI | Variable to set |
| --- | --- | --- |
| Claude | `CLAUDE_CODE_EXECUTABLE` if set; otherwise `claude` on `PATH` when it is Claude Code 2.1.328 or newer; otherwise the adapter's bundled CLI. | None needed when `claude` is on `PATH`. To pin another executable on a host, run `tightbeam host-env-set --host <host> --harness claude 'CLAUDE_CODE_EXECUTABLE=<absolute path>' --as-user <adminUserId>`. |
| Codex | `CODEX_PATH` if set; otherwise the copy bundled with the Codex adapter. Setup sets `CODEX_PATH` to the `codex` found on `PATH` when you have not set it. | `CODEX_PATH=<absolute path to codex>` when running setup, or on a host with `tightbeam host-env-set --host <host> --harness codex 'CODEX_PATH=<absolute path>' --as-user <adminUserId>`. |
| OpenCode | `opencode` on `PATH`. Without it, OpenCode is not offered. It has no sign-in of its own: it uses the API keys and local providers already added to Tightbeam. See [OpenCode](docs/AGENTS-AND-SETTINGS.md#opencode). | None. |
| Antigravity | Off unless `TIGHTBEAM_ANTIGRAVITY_INTERACTIVE=true`. Tightbeam then downloads and verifies its own pinned `agy`, unless both explicit paths are set. | `TIGHTBEAM_ANTIGRAVITY_INTERACTIVE=true`, plus both `TIGHTBEAM_ANTIGRAVITY_CLI=<absolute path to agy>` and `TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME=<absolute path to its profile directory>` to use an installed `agy`. Setting only one of the two paths is refused. |

After either install, open Tightbeam to get started. Agents can [learn kungfu](docs/AGENTS-AND-SETTINGS.md#archetypes-and-kungfu), such as Uncle Enzo for software projects.

## Documentation

- [Agents, archetypes, and settings](docs/AGENTS-AND-SETTINGS.md)
- [Checking and removing an installation](docs/OPERATING.md)
- [Existing installations and upgrades](docs/UPGRADE.md); on a production
  systemd host, install and restart with
  [`tightbeam deploy`](docs/UPGRADE.md#production-hosts-install-and-restart-with-tightbeam-deploy)
- [Architecture](docs/ARCHITECTURE.md) and [adding a machine](docs/SATELLITE.md)
- [Developing Tightbeam](docs/DEVELOPMENT.md)
- [Provider capacity and live updates](docs/accounts-capacity.md)

## License

Tightbeam is licensed under the [MIT License](LICENSE).
