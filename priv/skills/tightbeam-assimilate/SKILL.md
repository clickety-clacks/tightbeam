---
name: tightbeam-assimilate
description: Onboard a machine as a tightbeam host — the complete assimilation ceremony (probe, credentials, archetype WHERE, restart, verify). Use when the operator asks to assimilate a machine.
---

Assimilation onboards a machine as a host. It is a CEREMONY you can run
end-to-end when the operator asks — no source-diving, no guessing; this
section is the complete procedure.

1. `tightbeam assimilate <ssh-dest> --as-user <operatorId>` (admin act —
   run it AS the operator who asked). <ssh-dest> is anything ssh resolves
   (tailnet names work). Preconditions the probe checks for you: key-based
   ssh access, node, npm and rsync on the target, and the CLI of every
   harness being enabled (`claude`, `codex`) — those are the operator's to
   install, never assimilation's, and the probe sees only what a
   non-interactive ssh session sees. Useful flags: --name <hostname>
   (defaults from the destination), --harness claude,codex, --dry-run
   (runs the probe for real and writes nothing, so it can and does fail).
   Adapters are installed at the exact versions the gateway launches with,
   so a new satellite needs no `tightbeam update-clients` afterwards.
1b. Cross-architecture satellites. The CLI step depends on the satellite's
   OS/CPU (published release packages exist only for Linux x86-64 and macOS
   on Apple silicon):
   - Same OS/CPU as the control node: it ships the control node's own CLI.
   - Linux x86-64 control node, macOS Apple-silicon satellite: it fetches
     and verifies that release's published macOS CLI.
   - Any other macOS satellite (an Intel Mac, or an Apple-silicon Mac from a
     control node that is neither Linux x86-64 nor an Apple-silicon Mac):
     the CLI step FAILS and assimilation stops. Installing a CLI by hand and
     re-running does not clear it; the ceremony supplies no CLI for that
     pairing.
   - Any other mismatch: it SKIPS the CLI step with a warning and continues.
     The warning's "build for <target> and re-run" hint does not work from
     the control node: re-running still skips. Only a Linux x86-64 satellite
     (for example from a macOS control node) has a published CLI to install
     by hand; for any other satellite there is none.
   To install it on a Linux x86-64 satellite, use the release the control
   node runs (`tightbeam --version` gives its version; the `tag` in its
   package's `release-provenance.json` names the exact release). From that
   GitHub release, download `tightbeam-<version>-linux-x86_64-<commit>.tgz`
   (`<commit>` is the first seven characters of the release's source commit)
   and `SHA256SUMS`, check it with `sha256sum -c SHA256SUMS --ignore-missing`,
   and extract it. From that same package, install `tightbeam/bin/tightbeam`
   at `<base-dir>/bin/tightbeam` and `tightbeam/libexec/harklight-agent` at
   `<base-dir>/libexec/harklight-agent`, both executable (the CLI runs the
   Harklight Agent beside it). Then re-run assimilate — every other step is
   idempotent.
2. Credentials. Doctrine: every {org, host, harness} gets its OWN grant —
   the ceremony's ONBOARD step runs the harness's login on the satellite,
   which needs an interactive terminal. YOU do not have one: assimilate
   will print the per-harness login commands instead — relay them to the
   operator VERBATIM and say plainly that this step is theirs. A
   "credentials missing" result is not failure: the host registers anyway
   and degrades visibly (turns there fail with an auth marker) until the
   operator onboards it. Never work around this with --push-credentials
   unless the operator explicitly chooses it — pushed copies share a
   grant, and shared grants revoke each other on refresh.
3. Allow placement. A registered host is usable only where an archetype's
   WHERE admits it. Archetypes are TOML manifests at
   `$TIGHTBEAM_HOME/identity/archetypes/<name>.toml`. The built-in
   "default" archetype has NO file; writing `default.toml` overrides it —
   minimal contents to admit a new host alongside the gateway's own:

       name = "default"
       where = ["<gateway-host>", "<new-host>"]

   Editing `where` alone never touches guidance, so it costs no session
   its memory.
4. Restart to apply. Archetype manifests load at substrate BOOT: a
   manifest edit takes effect at the next gateway restart, not before.
   Say so in your report — "registered and allowed; takes effect on the
   next substrate restart" — and never sit waiting for it silently.
5. Verify. After the restart: the host appears in `tightbeam list`, and
   `spawn --host <name>` places a session there.
