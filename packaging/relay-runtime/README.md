# Optional Harklight people relay

Tightbeam setup, upgrades, and gateway startup leave this relay and any
existing relay installation alone. Run it only from a dedicated operator
account with Tightbeam relay permissions and an enrolled Harklight
connection. It runs the Harklight Agent that Tightbeam bundles. The relay uses Python 3.10 or later and its standard library.
Use Server 0.2.34 or later for the group-capable relay.
The Server must explicitly enable groups for group operations. Use the compatible Tightbeam CLI and gateway with the authenticated
people-wait readiness capability. Keep the
normal tightbeam executable on the relay's PATH. The steps below give the
relay a private launcher for the bundled Agent, which does not use or change
any harklight-agent you installed yourself.

The upstream relay source, license, Git identity, and file checksums are
in source/. The examples and service definitions shipped there are inert.
Use the persistent Linux service described here in place of the upstream
finite-run timer. Run only one process or supervisor for each relay state
directory. Stop any previous foreground process and disable and stop any
previous timer before switching that directory to the persistent watcher.

## Install explicitly

In the unpacked Tightbeam archive, change directory to
optional/harklight-people-relay and copy the code into your account.

    runtime="$HOME/.local/share/tightbeam/people-relay"
    config="$HOME/.config/harklight-people-relay/config.json"
    install -d -m 0755 "$runtime"
    install -d -m 0700 "$(dirname "$config")"
    cp -R source/. "$runtime/"
    install -d -m 0755 "$runtime/libexec"
    printf '%s\n' '#!/bin/sh' \
      '# Leave this directory out of PATH so the launcher cannot find itself.' \
      'PATH=$(printf %s "$PATH" | tr : "\n" | grep -Fxv -- "$(dirname -- "$0")" | paste -sd : -)' \
      'exec tightbeam harklight-agent "$@"' >"$runtime/libexec/harklight-agent"
    chmod 0755 "$runtime/libexec/harklight-agent"

The relay finds that launcher first and it runs the Agent bundled with the
tightbeam on the relay's PATH, so an upgraded Tightbeam is used the next time
the relay starts an Agent command. That tightbeam must be a packaged install.

If the config does not already exist, copy source/config.example.json to
the config path with mode 0600. Edit the config to point to the existing
Agent connection and authorized sender. Use the connection Tightbeam owns, not
`harklight-agent`'s default directory. Keep the config, the connection,
the state database and its Agent journal outside the copied code directory.

### Linux

The archive's systemd/ directory holds a user service template. It expects
the paths shown above and creates the private state directory under the
user service manager's state root (normally ~/.local/state). It looks
for Tightbeam in ~/.local/bin and standard system locations, and runs the
Agent only through the code directory's libexec/ launcher. It refuses to
start if the launcher or Tightbeam's bundled Agent is missing. If it needs a different executable search path, set PATH
in a user-service override and keep that libexec/ directory first.

To install the template without starting the relay, run these commands
from optional/harklight-people-relay.

    unit=harklight-people-relay-watch.service
    install -d "$HOME/.config/systemd/user"
    install -m 0644 "systemd/$unit" "$HOME/.config/systemd/user/$unit"
    systemctl --user daemon-reload

If you are replacing the upstream timer for this state directory, disable
the timer and stop its running finite service before enabling the watcher.

    systemctl --user disable --now harklight-people-relay.timer
    systemctl --user stop harklight-people-relay.service

To opt in to startup and run it now, run this separate command.

    systemctl --user enable --now harklight-people-relay-watch.service

To remove the service, disable and stop it first, remove the copied unit,
and reload the user manager. Remove the code directory only after stopping
any relay process that uses it.

    unit=harklight-people-relay-watch.service
    systemctl --user disable --now "$unit" &&
      rm -- "$HOME/.config/systemd/user/$unit" &&
      systemctl --user daemon-reload

### macOS

The archive provides no launchd service. To start the relay in the foreground:

    state="$HOME/.local/state/harklight-people-relay"
    install -d -m 0700 "$state"
    test -x "$runtime/libexec/harklight-agent" &&
      PATH="$runtime/libexec:$PATH" python3 "$runtime/relay.py" --config "$config" --state-dir "$state" --watch

Stop it with Ctrl-C before removing the code directory.

After stopping the relay, remove the copied code on either platform.

    rm -r -- "$HOME/.local/share/tightbeam/people-relay"

Keep the config, connection, database and journal in place. Back up and restore the database and journal
together.
