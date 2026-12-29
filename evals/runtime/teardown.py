"""Controller-owned namespace end evidence, separate from case scoring."""

from copy import deepcopy
import json
import os
from pathlib import Path
import select
import time


def identity(pid):
    # Read only lifecycle metadata for the owned launcher and its reported init.
    # Never inspect process environments, command lines or arbitrary descendants.
    root = Path('/proc') / str(pid)
    fields = (root / 'stat').read_text().rsplit(')', 1)[1].split()
    status = (root / 'status').read_text().splitlines()
    nspids = next(line.split()[1:] for line in status if line.startswith('NSpid:'))
    return {'pid': pid, 'parent': int(fields[1]), 'starttime': int(fields[19]),
            'nspid': [int(value) for value in nspids],
            'pid_namespace': (root / 'ns/pid').stat().st_ino}


class NamespaceWitness:
    def __init__(self, component):
        self.controller_pid = os.getpid()
        self.info_fd = self.pidfd = None
        self.process = None
        self.data = {'component': component, 'scope': 'owned_bwrap_pid_namespace',
                     'launch': 'not_invoked', 'mode': 'default_pid1',
                     'outer_wait': {'status': 'unverified'},
                     'namespace_init': {'status': 'unverified', 'exit_observed': False},
                     'cleanup': {'status': 'unverified'}}

    def unavailable(self, reason, error=None):
        self.data['namespace_init'].update(status='unverified', reason=reason)
        if error is not None:
            self.data['namespace_init']['error_kind'] = type(error).__name__

    def prepare(self, command):
        # This is evidence eligibility, not a replacement launch policy.
        eligible = ('--unshare-all' in command and '--as-pid-1' not in command
                    and '--pidns' not in command and '--share-pid' not in command)
        self.data['scope_verified'] = eligible
        if not eligible:
            self.unavailable('unsupported_namespace_launch')
            return command, ()
        self.info_fd, write_fd = os.pipe2(os.O_CLOEXEC)
        return [command[0], '--info-fd', str(write_fd), *command[1:]], (write_fd,)

    def calling(self):
        self.data['launch'] = 'calling'

    def spawn_failed(self, error):
        # Popen's OSError path waits for its failed exec child. An asynchronous
        # interruption or any other exception cannot establish no launch.
        self.data['launch'] = 'spawn_failed_clean' if isinstance(error, OSError) else 'uncertain'
        self.data['launch_error_kind'] = type(error).__name__

    def bind(self, process, deadline):
        self.process = process
        self.data['launch'] = 'started'
        fd = None
        try:
            if os.getpid() != self.controller_pid or not self.data.get('scope_verified'):
                raise ValueError('controller_or_scope_mismatch')
            outer_before = identity(process.pid)
            if outer_before['parent'] != self.controller_pid or process.poll() is not None:
                raise ValueError('launcher_not_owned_and_live')
            chunks = []
            while True:
                remaining = max(0, deadline - time.monotonic())
                if not select.select([self.info_fd], [], [], remaining)[0]:
                    raise TimeoutError('namespace_info_unavailable')
                chunk = os.read(self.info_fd, 4096)
                if not chunk:
                    break
                chunks.append(chunk)
            reported = json.loads(b''.join(chunks))
            pid, namespace = reported['child-pid'], reported['pid-namespace']
            if type(pid) is not int or pid <= 0 or type(namespace) is not int or namespace <= 0:
                raise ValueError('invalid_namespace_identity')
            before = identity(pid)
            controller = identity(self.controller_pid)
            if (before['parent'] != process.pid or before['pid_namespace'] != namespace
                    or namespace == controller['pid_namespace'] or before['nspid'][-1] != 1
                    or len(before['nspid']) != len(controller['nspid']) + 1):
                raise ValueError('namespace_init_binding_mismatch')
            fd = os.pidfd_open(pid)
            after = identity(pid)
            outer_after = identity(process.pid)
            if before != after or outer_before != outer_after or process.poll() is not None:
                raise ValueError('namespace_identity_changed')
            if select.select([fd], [], [], 0)[0]:
                raise ValueError('namespace_init_already_exited')
            self.pidfd, fd = fd, None
            self.data['namespace_init'] = {
                'status': 'bound', 'source': 'bwrap-info-fd/proc-identity/pidfd',
                'controller_pid': self.controller_pid, 'outer': outer_after,
                'identity_before': before, 'identity_after': after,
                'bound_before_termination': True, 'exit_observed': False}
        except Exception as error:
            self.unavailable('namespace_binding_unavailable', error)
        finally:
            if fd is not None:
                os.close(fd)
            if self.info_fd is not None:
                os.close(self.info_fd)
                self.info_fd = None

    def finish(self, process, deadline):
        try:
            if process is not None and process is self.process and os.getpid() == self.controller_pid:
                code = process.poll()
                if type(code) is int:
                    self.data['outer_wait'] = {'status': 'ended', 'returncode': code}
                if self.pidfd is not None:
                    poller = select.poll()
                    poller.register(self.pidfd, select.POLLIN)
                    events = poller.poll(max(0, int((deadline - time.monotonic()) * 1000)))
                    ended = any(fd == self.pidfd and flags & select.POLLIN for fd, flags in events)
                    self.data['namespace_init'].update(status='ended' if ended else 'unverified',
                                                       exit_observed=ended)
            elif self.data['launch'] not in ('not_invoked', 'spawn_failed_clean'):
                self.unavailable('owned_process_handle_unavailable')
        except Exception as error:
            self.unavailable('namespace_exit_unavailable', error)
        finally:
            for name in ('info_fd', 'pidfd'):
                fd = getattr(self, name)
                if fd is not None:
                    os.close(fd)
                    setattr(self, name, None)

    def receipt(self):
        value = deepcopy(self.data)
        never = value['launch'] in ('not_invoked', 'spawn_failed_clean')
        ended = (value['launch'] == 'started' and value.get('scope_verified') is True
                 and value['outer_wait']['status'] == 'ended'
                 and value['namespace_init']['status'] == 'ended'
                 and value['namespace_init']['exit_observed'] is True)
        value['process_end'] = 'never_started' if never else 'ended' if ended else 'unverified'
        value['status'] = ('succeeded' if (never or ended) and value['cleanup']['status'] == 'succeeded'
                           else 'unverified')
        return value


def write_receipt(output, components, cleanup_ok):
    receipts = [component.receipt() for component in components.values()]
    value = {'schema_version': 1, 'source': 'controller-owned namespace lifecycle',
             'kernel_release': os.uname().release, 'components': receipts,
             'cleanup': {'status': 'succeeded' if cleanup_ok else 'unverified'},
             'status': ('succeeded' if receipts and cleanup_ok
                        and all(row['status'] == 'succeeded' for row in receipts) else 'unverified')}
    Path(output, 'teardown-witness.json').write_text(json.dumps(value, indent=2) + '\n')
    return value
