//! The process table, read through each platform's own API.
//!
//! Read through a syscall rather than shelled out to on purpose. The gateway runs as a
//! LaunchDaemon whose PATH does not carry `/usr/sbin`, and a bare command name in this
//! layer has already cost this org three rounds (`lsof`, `security`). `ps` would be a
//! fourth: parsing its columns is a second guess on top of the first.

use std::collections::{BTreeSet, HashMap};
use std::io;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct ProcessStartTime {
    pub(crate) seconds: libc::time_t,
    pub(crate) microseconds: i32,
}

/// An observed process identity, ancestry, group, and stop/exit state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Process {
    pub(crate) pid: libc::pid_t,
    pub(crate) ppid: libc::pid_t,
    pub(crate) pgid: libc::pid_t,
    pub(crate) start_time: ProcessStartTime,
    pub(crate) stopped: bool,
    pub(crate) zombie: bool,
    #[cfg(target_os = "macos")]
    pub(crate) unique_id: u64,
    #[cfg(target_os = "macos")]
    pub(crate) id_version: u32,
}

/// One enumeration retaining each row's birth identity with its ancestry metadata.
/// Rows can change during enumeration; the sweep validates them against retained process
/// capabilities before granting signal authority. A new round captures a fresh table.
pub(crate) struct Snapshot {
    processes: Vec<Process>,
}

impl Snapshot {
    pub(crate) fn capture() -> Result<Self, String> {
        #[cfg(test)]
        if let Some(reason) = CAPTURE_FAILURE.with(|failure| failure.take()) {
            return Err(reason);
        }
        Ok(Self {
            processes: read_process_table()?,
        })
    }

    #[cfg(test)]
    pub(crate) fn of(processes: Vec<Process>) -> Self {
        Self { processes }
    }

    /// Every live process in `pgid`, plus everything descended from one of them.
    ///
    /// The group is the authorized root because it is the identity the caller already
    /// proved; parentage is the extension, because a process that took itself out of the
    /// group with `setsid` leaves no other evidence that it is ours.
    ///
    /// Group 1 is refused outright, and `pid <= 1` is never entered or returned. init leads
    /// group 1 and every daemon the kernel reparented sits in it, so a walk that accepted it
    /// would return most of the machine — the one mistake here that cannot be apologised
    /// for. No harness can ask for it: a launch's recorded group is the pid of a `setsid`
    /// leader, and that is never 1.
    pub(crate) fn group_tree(&self, pgid: libc::pid_t) -> BTreeSet<libc::pid_t> {
        if pgid <= 1 {
            return BTreeSet::new();
        }

        let mut children: HashMap<libc::pid_t, Vec<libc::pid_t>> = HashMap::new();
        for process in &self.processes {
            if process.pid > 1 {
                children.entry(process.ppid).or_default().push(process.pid);
            }
        }

        let mut tree: BTreeSet<libc::pid_t> = self
            .processes
            .iter()
            .filter(|process| process.pgid == pgid && process.pid > 1)
            .map(|process| process.pid)
            .collect();

        // Insert-then-push is what makes this terminate whatever the table says. A process
        // table can name a cycle (its own reading raced a reparent); a pid already in the
        // set is never queued again, so a cycle is walked once and not forever.
        let mut queue: Vec<libc::pid_t> = tree.iter().copied().collect();
        while let Some(pid) = queue.pop() {
            for child in children.get(&pid).into_iter().flatten() {
                if tree.insert(*child) {
                    queue.push(*child);
                }
            }
        }

        tree
    }

    pub(crate) fn process(&self, pid: libc::pid_t) -> Option<&Process> {
        self.processes.iter().find(|process| process.pid == pid)
    }

    /// Processes whose process group is exactly `pgid`.
    pub(crate) fn group_members(&self, pgid: libc::pid_t) -> Vec<Process> {
        if pgid <= 1 {
            return Vec::new();
        }

        self.processes
            .iter()
            .filter(|process| process.pid > 1 && process.pgid == pgid)
            .copied()
            .collect()
    }

    /// The distinct process groups those pids sit in, including detached escapees.
    #[cfg(test)]
    pub(crate) fn process_groups(&self, pids: &BTreeSet<libc::pid_t>) -> BTreeSet<libc::pid_t> {
        self.processes
            .iter()
            .filter(|process| pids.contains(&process.pid))
            .map(|process| process.pgid)
            .filter(|pgid| *pgid > 1)
            .collect()
    }
}

#[cfg(test)]
thread_local! {
    pub(crate) static CAPTURE_FAILURE: std::cell::Cell<Option<String>> = const { std::cell::Cell::new(None) };
}

/// Every pid the kernel will name, into a buffer big enough to have held one more.
///
/// The kernel quotes a size and then the table grows underneath the answer, so a buffer
/// that comes back EXACTLY full may have been truncated — and a truncated table silently
/// loses the escapee this whole sweep exists to find. Room to spare is the proof it was
/// not truncated, so the buffer is grown until the answer does not fill it.
///
/// BOUNDED, and the bound is load-bearing rather than a formality: this runs inside the
/// kill floor, where a loop that never settled would let the gateway's 5s call expire as
/// `sigkill_delivery_unconfirmed` — a kill_failed row, and a fence on the adapter key —
/// over a process table. Giving up reports incomplete cleanup; the floor retains and
/// cleans up the process capabilities it already captured.
///
/// `proc_listallpids` answers in PIDS, not bytes. It is a wrapper over `proc_listpids`,
/// which answers in bytes, and it has already divided by `sizeof(int)` before it returns.
/// Dividing again is the defect review caught at 9e8245c: it kept the first quarter of the
/// table (1635 pids read, 408 kept) and dropped the rest. That failure is invisible to any
/// test that spawns its own tree, because a newly forked process is at the FRONT of the
/// list and survives the truncation — the leak only appears for a harness whose group has
/// since been pushed past the cut by newer processes. `the_live_process_table_reaches_the_oldest_process`
/// is the assertion that now fails instead of passing quietly.
#[cfg(target_os = "macos")]
fn list_all_pids() -> Result<Vec<i32>, String> {
    let mut capacity = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    if capacity <= 0 {
        return Err(format!(
            "process table size unavailable: {}",
            std::io::Error::last_os_error()
        ));
    }

    for _ in 0..8 {
        let mut pids = vec![0i32; capacity as usize + 64];
        let listed = unsafe {
            libc::proc_listallpids(
                pids.as_mut_ptr().cast(),
                (pids.len() * size_of::<i32>()) as libc::c_int,
            )
        };
        if listed <= 0 {
            return Err(format!(
                "process table unavailable: {}",
                std::io::Error::last_os_error()
            ));
        }

        let listed = listed as usize;
        if listed < pids.len() {
            pids.truncate(listed);
            return Ok(pids);
        }
        capacity = pids.len() as libc::c_int * 2;
    }

    Err("process table still filled a buffer doubled eight times".to_string())
}

/// `proc_listallpids` + `proc_pidinfo`: the documented libproc reading of the table.
///
/// A pid that fails `proc_pidinfo` is DROPPED rather than guessed at. Between the listing
/// and the query it may have exited, and a kernel process was never ours to begin with —
/// either way an entry we cannot read is one we cannot show is a harness descendant, and
/// this sweep signals nothing it cannot show.
#[cfg(target_os = "macos")]
fn read_process_table() -> Result<Vec<Process>, String> {
    let pids = list_all_pids()?;

    let mut processes = Vec::with_capacity(pids.len());
    for pid in pids {
        if pid > 0 {
            if let Ok(process) = read_process(pid) {
                processes.push(process);
            }
        }
    }

    Ok(processes)
}

/// `/proc` IS linux's process-table API; there is nothing lower to call.
///
/// An entry that cannot be read or parsed is dropped for the same reason as darwin's:
/// a process that exited under the walk is not evidence of anything.
#[cfg(target_os = "linux")]
fn read_process_table() -> Result<Vec<Process>, String> {
    let entries = std::fs::read_dir("/proc")
        .map_err(|error| format!("process table unavailable: {error}"))?;

    let mut processes = Vec::new();
    for entry in entries.flatten() {
        let Ok(pid) = entry.file_name().to_string_lossy().parse::<libc::pid_t>() else {
            continue;
        };
        if let Ok(process) = read_process(pid) {
            processes.push(process);
        }
    }

    Ok(processes)
}

/// Field 2 of `/proc/<pid>/stat` is the executable name IN PARENTHESES, and it is the
/// process's own to choose: `sh -c 'exec -a ") 1 2 3 (" sleep 60'` puts spaces and both
/// parentheses inside it. Splitting on whitespace from the left reads that name as the
/// ppid and pgrp columns — a process could then NAME ITSELF out of this sweep. The last
/// `)` in the line is the one unambiguous landmark, so everything is read relative to it.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn parse_proc_stat(pid: libc::pid_t, stat: &str) -> Option<Process> {
    parse_proc_stat_with_diagnostics(pid, stat, &mut io::stderr())
}

#[cfg(any(target_os = "linux", test))]
fn parse_proc_stat_with_diagnostics(
    pid: libc::pid_t,
    stat: &str,
    stderr: &mut impl io::Write,
) -> Option<Process> {
    fn field<T: std::str::FromStr<Err = std::num::ParseIntError>>(
        value: &str,
        label: &str,
        stderr: &mut impl io::Write,
    ) -> Option<T> {
        match value.parse() {
            Ok(parsed) => Some(parsed),
            Err(cause) => {
                let _ = writeln!(
                    stderr,
                    "process identity: invalid stat {label} ({:?})",
                    cause.kind()
                );
                None
            }
        }
    }

    let tail = &stat[stat.rfind(')')? + 1..];
    let fields: Vec<_> = tail.split_ascii_whitespace().collect();
    let state = *fields.first()?;
    Some(Process {
        pid,
        ppid: field(fields.get(1)?, "parent PID", stderr)?,
        pgid: field(fields.get(2)?, "process group", stderr)?,
        start_time: ProcessStartTime {
            seconds: field(fields.get(19)?, "start time", stderr)?,
            microseconds: 0,
        },
        stopped: matches!(state, "T" | "t"),
        zombie: matches!(state, "Z" | "X"),
        #[cfg(target_os = "macos")]
        unique_id: 0,
        #[cfg(target_os = "macos")]
        id_version: 0,
    })
}

#[cfg(target_os = "linux")]
pub(crate) fn read_process(pid: libc::pid_t) -> io::Result<Process> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat"))?;
    parse_proc_stat(pid, &stat).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "process stat lacks identity metadata",
        )
    })
}

#[cfg(target_os = "macos")]
pub(crate) fn read_process(pid: libc::pid_t) -> io::Result<Process> {
    // XNU proc_info_private.h: PROC_PIDT_BSDINFOWITHUNIQID (18), with the
    // BSD fields and the audit identity read under the same proc reference.
    #[repr(C)]
    struct UniqueInfo {
        uuid: [u8; 16],
        unique_id: u64,
        parent_unique_id: u64,
        id_version: i32,
        parent_id_version: i32,
        reserved: [u64; 2],
    }
    #[repr(C)]
    struct Info {
        bsd: libc::proc_bsdinfo,
        unique: UniqueInfo,
    }
    let mut info: Info = unsafe { std::mem::zeroed() };
    let size = size_of::<Info>() as libc::c_int;
    let read = unsafe { libc::proc_pidinfo(pid, 18, 0, std::ptr::addr_of_mut!(info).cast(), size) };
    if read != size {
        return Err(if read == 0 {
            io::Error::last_os_error()
        } else {
            io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "incomplete BSD process identity",
            )
        });
    }
    Ok(Process {
        pid: info.bsd.pbi_pid as libc::pid_t,
        ppid: info.bsd.pbi_ppid as libc::pid_t,
        pgid: info.bsd.pbi_pgid as libc::pid_t,
        start_time: ProcessStartTime {
            seconds: info.bsd.pbi_start_tvsec as libc::time_t,
            microseconds: info.bsd.pbi_start_tvusec as i32,
        },
        stopped: info.bsd.pbi_status == 4, // SSTOP
        zombie: info.bsd.pbi_status == 5,  // SZOMB
        unique_id: info.unique.unique_id,
        id_version: info.unique.id_version as u32,
    })
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub(crate) fn read_process(_: libc::pid_t) -> io::Result<Process> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "process identities require Linux or macOS",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn malformed_process_fields_keep_the_fallback_and_omit_stat_content() {
        for (index, label) in [(1, "parent PID"), (2, "process group"), (19, "start time")] {
            let mut fields = vec!["1"; 20];
            fields[index] = "private-stat-value";
            let stat = format!("1 (private-process-name) {}", fields.join(" "));
            let mut warning = Vec::new();
            assert_eq!(
                parse_proc_stat_with_diagnostics(1, &stat, &mut warning),
                None
            );
            assert_eq!(
                String::from_utf8(warning).unwrap(),
                format!("process identity: invalid stat {label} (InvalidDigit)\n")
            );
        }
    }

    fn process(pid: libc::pid_t, ppid: libc::pid_t, pgid: libc::pid_t) -> Process {
        Process {
            pid,
            ppid,
            pgid,
            start_time: ProcessStartTime {
                seconds: 123,
                microseconds: 0,
            },
            stopped: false,
            zombie: false,
            #[cfg(target_os = "macos")]
            unique_id: 0,
            #[cfg(target_os = "macos")]
            id_version: 0,
        }
    }

    /// The measured pi 0.84.2 tree, which one `killpg` could not clear:
    /// leader 10421 in its own group, worker 10423 in the leader's group, and
    /// `sleep 400` at 10957 in a group of its OWN, reachable only as a grandchild.
    #[test]
    fn a_detached_grandchild_is_in_the_tree_and_its_own_group_is_collected() {
        let snapshot = Snapshot::of(vec![
            process(10421, 1, 10421),
            process(10423, 10421, 10421),
            process(10957, 10423, 10957),
            process(11000, 1, 11000),
        ]);

        let tree = snapshot.group_tree(10421);

        assert!(
            tree.contains(&10957),
            "the detached grandchild the floor orphans was not in the tree: {tree:?}"
        );
        assert!(
            !tree.contains(&11000),
            "an unrelated process was swept in: {tree:?}"
        );
        assert_eq!(
            snapshot.process_groups(&tree),
            BTreeSet::from([10421, 10957]),
            "the grandchild's own group is the one a single killpg never signals"
        );
    }

    /// Reparenting to init is what the capture recorded AFTER the kill, and it is also how
    /// a descendant can look mid-sweep. Ancestry to init is not ancestry to the harness.
    #[test]
    fn a_process_reparented_to_init_is_not_reachable_through_init() {
        let snapshot = Snapshot::of(vec![
            process(1, 0, 1),
            process(500, 1, 500),
            process(600, 1, 600),
        ]);

        let tree = snapshot.group_tree(500);

        assert_eq!(
            tree,
            BTreeSet::from([500]),
            "the walk went up through init and swept the machine: {tree:?}"
        );
    }

    /// init leads process group 1. A sweep that entered it would kill the box.
    #[test]
    fn group_one_is_never_walked() {
        let snapshot = Snapshot::of(vec![
            process(1, 0, 1),
            process(500, 1, 1),
            process(600, 500, 1),
        ]);

        assert!(
            snapshot.group_tree(1).is_empty(),
            "the sweep entered init's own process group"
        );
    }

    /// A table that names a cycle is a table read while the kernel was reparenting. It must
    /// not hang the floor: the sweep is what stands between a SIGKILLed harness and an
    /// orphan, and it does not get to spin instead.
    #[test]
    fn a_cycle_in_the_table_terminates() {
        let snapshot = Snapshot::of(vec![
            process(500, 600, 500),
            process(600, 500, 500),
            process(700, 600, 700),
        ]);

        assert_eq!(snapshot.group_tree(500), BTreeSet::from([500, 600, 700]));
    }

    /// The `comm` field is attacker-controlled text that contains the delimiter.
    #[test]
    fn a_command_name_full_of_parentheses_does_not_move_the_columns() {
        let stat =
            "4242 () 1 2 3 (evil)) S 4200 4100 4100 0 -1 4194304 0 0 0 0 0 0 0 0 0 0 0 0 123";

        assert_eq!(
            parse_proc_stat(4242, stat),
            Some(process(4242, 4200, 4100)),
            "a process renamed itself out of the sweep"
        );
    }

    #[test]
    fn an_ordinary_proc_stat_line_reads_its_parent_and_group() {
        let stat = "4242 (sleep) S 4200 4100 4100 0 -1 4194304 0 0 0 0 0 0 0 0 0 0 0 0 123";

        assert_eq!(parse_proc_stat(4242, stat), Some(process(4242, 4200, 4100)));
    }

    /// The floor runs on the machine the tests run on, so the real table has to be
    /// readable here — and this process has to be in it, with the parent and group it
    /// knows it has. A platform reader that silently returned nothing would make every
    /// sweep above vacuous.
    #[test]
    fn the_live_process_table_names_this_process_correctly() {
        let snapshot = Snapshot::capture().expect("the process table must be readable");
        let me = unsafe { libc::getpid() };

        let mine = snapshot
            .processes
            .iter()
            .find(|process| process.pid == me)
            .unwrap_or_else(|| panic!("the live table did not contain this process ({me})"));

        assert_eq!(mine.ppid, unsafe { libc::getppid() });
        assert_eq!(mine.pgid, unsafe { libc::getpgrp() });
    }

    /// The table must reach the OLDEST process, not merely the newest ones.
    ///
    /// This is the assertion that was missing at 9e8245c, and its absence is why a real
    /// truncation bug shipped through a green suite. `list_all_pids` divided
    /// `proc_listallpids`' answer by `sizeof(int)` — but that function already divides, so
    /// only the first quarter of the table survived. Every test in this file spawned its own
    /// processes and then looked for them, and `proc_listallpids` answers NEWEST FIRST
    /// (MEASURED on this host: 1618 pids, pid 1 at index 1616), so a freshly forked process
    /// is at the very front and rides out any truncation. The suite was green and the floor
    /// leaked an aged harness tree, which is exactly what review reproduced.
    ///
    /// launchd is the fixed point that cannot be gamed: always pid 1, always the oldest, and
    /// therefore always the LAST thing a truncated read would keep.
    #[test]
    #[cfg(target_os = "macos")]
    fn the_live_process_table_reaches_the_oldest_process() {
        let pids = list_all_pids().expect("the process table must be listable");

        assert!(
            pids.contains(&1),
            "the listing stopped before launchd: {} pids, ending {:?} — the table is \
             truncated and an aged harness tree would be invisible to the floor",
            pids.len(),
            &pids[pids.len().saturating_sub(3)..]
        );

        // The magnitude, alongside the mechanism above: a quartered table is the specific
        // shape of the shipped defect, and halving is comfortably inside a real reading's
        // drift between the sizing call and the fetch.
        let quoted = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
        assert!(
            pids.len() as i32 >= quoted / 2,
            "the kernel quoted {quoted} pids and the listing kept {} — most of the table \
             was dropped",
            pids.len()
        );
    }
}
