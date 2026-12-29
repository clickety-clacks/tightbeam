"""Fresh SSH workers inside the allocation, using native remote placement."""

import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import threading
import time

from guest import BoundaryUnavailable, Guest
from inside import pump


class Channel:
    def __init__(self, path, upstream):
        self.upstream = str(upstream)
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(str(path))
        self.listener.listen()
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                client, _ = self.listener.accept()
            except OSError:
                return
            upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                upstream.connect(self.upstream)
            except OSError:
                client.close()
                upstream.close()
                continue
            threading.Thread(target=pump, args=(client, upstream), daemon=True).start()
            threading.Thread(target=pump, args=(upstream, client), daemon=True).start()

    def close(self):
        self.listener.close()


class Worker(Guest):
    def __init__(self, root, package, template, runtime_dir, channels, model, index, controller, witness=None):
        self.index, self.name = index, f"eval-worker-{index}"
        channels = Path(channels) / self.name
        channels.mkdir()
        super().__init__(root, package, template, runtime_dir, channels, model, witness=witness)
        (self.base / "homes/eval").rename(self.base / "homes" / self.name)
        self.control = self.root / "control"
        self.control.mkdir(mode=0o700)
        self.links = [Channel(channels / (name + ".sock"), controller.channels / (upstream + ".sock"))
                      for name, upstream in (("inference", "inference"), ("service", "service"), ("control", "gateway"))]
        ssh_dir = controller.work / "home/.ssh"
        ssh_dir.mkdir(mode=0o700, exist_ok=True)
        client_key = ssh_dir / (self.name + ".key")
        for path in (self.control / "host_key", client_key):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(path)],
                           check=True, capture_output=True, timeout=30)
        shutil.copyfile(Path(str(client_key) + ".pub"), self.control / "authorized_keys")
        self.control.joinpath("sshd_config").write_text(
            "Port 22022\nListenAddress 127.0.0.1\nHostKey /control/host_key\n"
            "PidFile /work/sshd.pid\nAuthorizedKeysFile /control/authorized_keys\n"
            "PasswordAuthentication no\nKbdInteractiveAuthentication no\nUsePAM no\nStrictModes no\n"
            "AllowUsers eval\nAllowTcpForwarding no\nAllowAgentForwarding no\nX11Forwarding no\n"
            "Subsystem sftp internal-sftp\n"
            "SetEnv PATH=/opt/runtime/bin:/opt/package/bin:/opt/tools:/work/base/adapters/node_modules/.bin:/usr/bin:/bin "
            "HOME=/work/home TMPDIR=/work/tmp TIGHTBEAM_BASE_DIR=/work/base "
            "FAKE_MODEL_API_KEY=eval-placeholder npm_config_offline=true\n")
        # These keys are new local test control material. They are not imported
        # from a runner, provider account, user home or prior attempt.
        with (ssh_dir / "known_hosts").open("a") as output:
            output.write(self.name + " " + (self.control / "host_key.pub").read_text())
        (self.control / "host_key.pub").unlink()
        with (ssh_dir / "config").open("a") as output:
            output.write(f"Host {self.name}\n HostName 127.0.0.1\n Port {22022 + index}\n User eval\n"
                         f" IdentityFile /work/home/.ssh/{self.name}.key\n HostKeyAlias {self.name}\n"
                         " UserKnownHostsFile /work/home/.ssh/known_hosts\n StrictHostKeyChecking yes\n IdentitiesOnly yes\n")
        (ssh_dir / "config").chmod(0o600)
        (ssh_dir / "known_hosts").chmod(0o600)
        # The external controller uses the protected Unix control transport.
        client_configs = controller.work / "ssh-clients"
        client_configs.mkdir(mode=0o700, exist_ok=True)
        self.ssh_config = client_configs / self.name
        self.ssh_config.write_text(
            f"Host {self.name}\n HostName {self.name}\n User eval\n"
            f" IdentityFile {shlex.quote(str(client_key))}\n"
            f" UserKnownHostsFile {shlex.quote(str(ssh_dir / 'known_hosts'))}\n"
            " StrictHostKeyChecking yes\n IdentitiesOnly yes\n BatchMode yes\n ConnectTimeout 5\n"
            f" ProxyCommand socat STDIO UNIX-CONNECT:{shlex.quote(str(channels / 'ssh.sock'))}\n")
        self.ssh_config.chmod(0o600)
        self.controller = controller

    def command(self):
        command = super().command()
        # Replace only the lifecycle entrypoint, not the packaged CLI or helper.
        command[-1] = "/opt/runtime/worker_inside.py"
        position = command.index("--chdir")
        command[position:position] = ["--ro-bind", str(self.control), "/control"]
        return command

    def ssh(self, command):
        result = subprocess.run(["ssh", "-F", str(self.ssh_config), self.name, command],
                                capture_output=True, text=True, timeout=30,
                                env={"PATH": "/usr/bin:/bin", "HOME": str(self.control)})
        if result.returncode:
            raise RuntimeError("disposable worker command failed: " + result.stderr)
        return result.stdout

    def ready(self, seconds):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            self.witness.bind(self.process)
            if self.process.poll() is not None:
                raise RuntimeError("disposable SSH worker exited during boot")
            try:
                if self.ssh("printf worker-ready") == "worker-ready":
                    receipt = json.loads((self.channels / "worker-ready.json").read_text())
                    digest = self.ssh("sha256sum /opt/package/bin/tightbeam").split()[0]
                    expected = hashlib.sha256((self.package / "bin/tightbeam").read_bytes()).hexdigest()
                    if digest != expected:
                        raise RuntimeError("worker_native_cli_digest_mismatch")
                    receipt["native_cli_sha256"] = digest
                    receipt["sandbox_dependencies"] = self.dependency_readback()
                    self.witness.bind(self.process)
                    return receipt
            except (RuntimeError, OSError):
                # External daemon startup, not an agent or completion poll.
                time.sleep(0.1)
        raise RuntimeError("disposable SSH worker unavailable")

    def dependency_readback(self):
        # The packaged sandbox starts its Node dependency checker on this SSH
        # worker, before constructing the inner agent sandbox. Use the same
        # inherited PATH and Node spawnSync lookup, without a model or credentials.
        script = r'''
const {spawnSync} = require('node:child_process');
function lookup(command) {
  const result = spawnSync(command, ['/bin/true'], {
    encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 1000
  });
  return {exit_code: result.status,
    resolved: result.stdout?.trim() === '/bin/true' ? '/bin/true' : null};
}
const target = spawnSync('/bin/true', [], {stdio: 'ignore', timeout: 1000});
console.log(JSON.stringify({schema_version: 1,
  context: 'ssh-worker-before-native-sandbox', target: '/bin/true',
  staged_lookup: lookup('/opt/tools/which'), path_lookup: lookup('which'),
  target_exit_code: target.status}));
'''
        receipt = json.loads(self.ssh(shlex.join(["node", "-e", script])))
        (self.root / "sandbox-dependencies.json").write_text(json.dumps(receipt, indent=2) + "\n")
        expected = {"exit_code": 0, "resolved": "/bin/true"}
        if (receipt.get("staged_lookup") != expected or receipt.get("path_lookup") != expected
                or receipt.get("target_exit_code") != 0):
            raise BoundaryUnavailable("worker_sandbox_dependency_lookup_failed")
        return receipt

    def controller_endpoint(self):
        # Native registration provisions a host endpoint. Keep that trusted
        # host-control endpoint separate from per-session advertised metadata.
        (self.base / "gateway.json").write_text(json.dumps({
            "url": "http://127.0.0.1:18083", "cliToken": self.controller.cli_token, "machine": self.name}))
        (self.base / "gateway.json").chmod(0o600)

    def bootstrap(self, actor, note):
        directory = "/work/base/work/" + hashlib.sha256(actor["session"].encode()).hexdigest()[:12]
        command = "cd " + shlex.quote(directory) + " && " + shlex.join([
            "/opt/package/bin/tightbeam", "attest", actor["assignment"], "--kind", "progress", "--note", note])
        return json.loads(self.ssh(command))

    def close(self):
        try:
            super().close()
        finally:
            for link in self.links:
                link.close()
            shutil.rmtree(self.work, ignore_errors=False)
            shutil.rmtree(self.control, ignore_errors=False)
