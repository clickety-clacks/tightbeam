//! The terminal a vendor's interactive sign-in runs on.
//!
//! The vendor program gets a private terminal and this process keeps the
//! operator's. A sign-in that puts its terminal in raw mode then reads Ctrl-C
//! as a key it may ignore, but that is its own terminal: on the operator's,
//! Ctrl-C still signals this process, which ends the sign-in.

use std::io::{self, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};

use crate::child_process::nonblocking;

const OPERATOR: libc::c_int = libc::STDIN_FILENO;

pub(crate) struct SignInTerminal {
    master: OwnedFd,
    saved: libc::termios,
    typed: Vec<u8>,
}

impl SignInTerminal {
    /// Give `command` a private terminal, as the leader of its own session.
    /// `None`, with the command unchanged, when this process does not hold a
    /// terminal in the foreground.
    pub(crate) fn open(command: &mut Command) -> io::Result<Option<Self>> {
        if unsafe { libc::isatty(OPERATOR) != 1 || libc::tcgetpgrp(OPERATOR) != libc::getpgrp() } {
            return Ok(None);
        }

        let mut saved: libc::termios = unsafe { std::mem::zeroed() };
        check(unsafe { libc::tcgetattr(OPERATOR, &mut saved) })?;
        let mut size: libc::winsize = unsafe { std::mem::zeroed() };
        unsafe { libc::ioctl(OPERATOR, libc::TIOCGWINSZ, &mut size) };

        let (mut master, mut slave) = (-1, -1);
        let mut modes = saved;
        check(unsafe {
            libc::openpty(
                &mut master,
                &mut slave,
                std::ptr::null_mut(),
                &mut modes,
                &mut size,
            )
        })?;
        let (master, slave) =
            unsafe { (OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave)) };
        // openpty leaves both open across exec. A child holding the master would
        // keep its own terminal alive after this process is gone.
        for fd in [&master, &slave] {
            check(unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) })?;
        }
        nonblocking(master.as_raw_fd()).map_err(io::Error::other)?;

        command.stdin(Stdio::from(slave));
        unsafe {
            command.pre_exec(|| {
                check(libc::setsid())?;
                check(libc::ioctl(libc::STDIN_FILENO, libc::TIOCSCTTY as _, 0))
            });
        }

        // Keys go to the private terminal as typed, which echoes or edits them as
        // the program asks. Only the interrupt key keeps its meaning here. Reads
        // return at once when nothing was typed.
        modes.c_iflag &= !(libc::ICRNL | libc::INLCR | libc::IGNCR | libc::IXON);
        modes.c_lflag &= !(libc::ICANON | libc::ECHO | libc::IEXTEN);
        modes.c_lflag |= libc::ISIG;
        modes.c_cc[libc::VQUIT] = libc::_POSIX_VDISABLE;
        modes.c_cc[libc::VSUSP] = libc::_POSIX_VDISABLE;
        modes.c_cc[libc::VMIN] = 0;
        modes.c_cc[libc::VTIME] = 0;
        check(unsafe { libc::tcsetattr(OPERATOR, libc::TCSANOW, &modes) })?;

        Ok(Some(Self {
            master,
            saved,
            typed: Vec::new(),
        }))
    }

    /// Pass on what the operator typed, and show what the private terminal
    /// printed: the echo, and anything the program wrote to `/dev/tty`.
    pub(crate) fn relay(&mut self) {
        let master = self.master.as_raw_fd();
        let mut chunk = [0u8; 4096];

        while let Some(count) = moved(unsafe {
            libc::read(OPERATOR, chunk.as_mut_ptr().cast(), chunk.len())
        }) {
            self.typed.extend_from_slice(&chunk[..count]);
        }
        while !self.typed.is_empty()
            && let Some(count) = moved(unsafe {
                libc::write(master, self.typed.as_ptr().cast(), self.typed.len())
            })
        {
            self.typed.drain(..count);
        }
        let mut stdout = io::stdout();
        while let Some(count) =
            moved(unsafe { libc::read(master, chunk.as_mut_ptr().cast(), chunk.len()) })
        {
            let _ = stdout
                .write_all(&chunk[..count])
                .and_then(|()| stdout.flush());
        }
    }
}

impl Drop for SignInTerminal {
    fn drop(&mut self) {
        unsafe { libc::tcsetattr(OPERATOR, libc::TCSANOW, &self.saved) };
    }
}

fn check(result: libc::c_int) -> io::Result<()> {
    if result == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

/// The bytes one read or write moved, or `None` when it moved none: there is
/// nothing more for now, or the program has closed its terminal.
fn moved(count: isize) -> Option<usize> {
    usize::try_from(count).ok().filter(|count| *count > 0)
}
