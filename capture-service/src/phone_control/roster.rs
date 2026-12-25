//! Editor lifetime evidence for discovery. This grants no authority.
use super::{ControllerRegistry, Refusal, random_hex};
use std::collections::BTreeSet;
#[cfg(target_os = "linux")]
use std::{collections::BTreeMap, path::Path};
use tokio::net::UnixStream;

#[derive(Default)]
pub(super) struct Roster {
    #[cfg(target_os = "linux")]
    owners: BTreeMap<i32, (std::os::fd::OwnedFd, String)>,
    prefix: Option<String>,
    incomplete: bool,
    previous: Option<Snapshot>,
}

#[derive(Clone, PartialEq, Eq)]
pub(in crate::phone_control) struct Snapshot {
    pub(in crate::phone_control) state: &'static str,
    pub(in crate::phone_control) ids: Vec<String>,
    pub(in crate::phone_control) stamp: String,
}

#[cfg(target_os = "linux")]
fn prefix(path: &Path) -> String {
    use sha2::{Digest, Sha256};
    format!(
        "@louiselm-{}-",
        crate::hex::lower_hex(&Sha256::digest(path.as_os_str().as_encoded_bytes()))
    )
}

impl Roster {
    pub(super) fn observe(&mut self, stream: &UnixStream, id: &str) {
        self.previous = None;
        if self.pin(stream, id).is_none() {
            // Losing even one lifetime prevents an all-exited claim for this receiver.
            self.incomplete = true;
        }
    }

    #[cfg(target_os = "linux")]
    fn pin(&mut self, stream: &UnixStream, id: &str) -> Option<()> {
        let address = stream.local_addr().ok()?;
        let name = prefix(address.as_pathname()?);
        if self.prefix.get_or_insert(name.clone()) != &name {
            return None;
        }
        let pid = stream.peer_cred().ok()?.pid()?;
        let Some(fd) = lifetime(pid)? else {
            // A short-lived editor already left. Nothing remains to track.
            return Some(());
        };
        // SO_PEERCRED refers to the original peer. A reaped peer must not
        // lend its recycled numeric PID to a replacement between lookups.
        if stream.peer_cred().ok()?.pid()? != pid {
            return None;
        }
        self.reap()?;
        if self.owners.len() >= 64 && !self.owners.contains_key(&pid) {
            return None;
        }
        self.owners.insert(pid, (fd, id.to_owned()));
        Some(())
    }

    #[cfg(target_os = "linux")]
    fn reap(&mut self) -> Option<()> {
        let mut complete = true;
        self.owners.retain(|_, (fd, _)| {
            alive(fd).unwrap_or_else(|| {
                // Keep the pin for another sample. A failed poll never proves exit.
                complete = false;
                true
            })
        });
        complete.then_some(())
    }

    #[cfg(target_os = "linux")]
    fn state(&mut self, ids: &[String], markers: Option<&BTreeSet<i32>>) -> Option<&'static str> {
        self.reap()?;
        self.prefix.as_deref()?;
        if self.incomplete
            || self.owners.len() != ids.len()
            || self
                .owners
                .values()
                .any(|(_, id)| ids.binary_search(id).is_err())
        {
            return None;
        }
        if markers?.iter().ne(self.owners.keys()) {
            return None;
        }
        Some(if ids.is_empty() { "stopped" } else { "running" })
    }

    #[cfg(not(target_os = "linux"))]
    fn pin(&mut self, _: &UnixStream, _: &str) -> Option<()> {
        None
    }

    #[cfg(not(target_os = "linux"))]
    fn state(&mut self, _: &[String], _: Option<&BTreeSet<i32>>) -> Option<&'static str> {
        None
    }
}

/// Pin a live process. `Some(None)` is a proven exit, `None` is missing evidence.
#[cfg(target_os = "linux")]
#[allow(
    clippy::option_option,
    reason = "an exit differs from missing evidence"
)]
fn lifetime(pid: i32) -> Option<Option<std::os::fd::OwnedFd>> {
    use rustix::process::{Pid, PidfdFlags, pidfd_open};
    match pidfd_open(Pid::from_raw(pid)?, PidfdFlags::empty()) {
        Ok(fd) => Some(alive(&fd)?.then_some(fd)),
        Err(rustix::io::Errno::SRCH) => Some(None),
        Err(_) => None,
    }
}

#[cfg(target_os = "linux")]
fn alive(fd: &std::os::fd::OwnedFd) -> Option<bool> {
    use rustix::event::{PollFd, PollFlags, Timespec, poll};
    let mut fds = [PollFd::new(fd, PollFlags::IN)];
    poll(&mut fds, Some(&Timespec::default())).ok()?;
    let events = fds[0].revents();
    if events.is_empty() {
        Some(true)
    } else if events.contains(PollFlags::IN) && (events - PollFlags::IN - PollFlags::HUP).is_empty()
    {
        Some(false)
    } else {
        None
    }
}

// An unconnected editor binds its marker before its first connection attempt.
// Markers only veto a verdict. They cannot establish a live peer or an exit.
fn editor_pids(table: &[u8], prefix: &str) -> Option<BTreeSet<i32>> {
    let mut lines = table.strip_suffix(b"\n")?.split(|&b| b == b'\n');
    if !lines
        .next()?
        .split(u8::is_ascii_whitespace)
        .filter(|s| !s.is_empty())
        .eq(b"Num RefCount Protocol Flags Type St Inode Path".split(u8::is_ascii_whitespace))
    {
        return None;
    }
    let mut pids = BTreeSet::new();
    for line in lines {
        let mut fields = line
            .split(u8::is_ascii_whitespace)
            .filter(|s| !s.is_empty());
        fields.nth(6)?;
        let Some(marker) = fields
            .next()
            .and_then(|name| name.strip_prefix(prefix.as_bytes()))
        else {
            continue;
        };
        let (pid, transport) = std::str::from_utf8(marker).ok()?.split_once('-')?;
        transport.parse::<u64>().ok()?;
        if !pids.insert(pid.parse().ok()?) || pids.len() > 64 {
            return None;
        }
    }
    Some(pids)
}

fn markers(prefix: &str) -> Option<BTreeSet<i32>> {
    use std::io::Read;
    const LIMIT: usize = 4 * 1024 * 1024;
    let mut table = Vec::new();
    let file = std::fs::File::open("/proc/thread-self/net/unix").ok()?;
    if file.take(LIMIT as u64 + 1).read_to_end(&mut table).ok()? > LIMIT {
        return None;
    }
    editor_pids(&table, prefix)
}

impl ControllerRegistry {
    pub(in crate::phone_control) fn snapshot(&self) -> Result<Snapshot, Refusal> {
        // Read procfs on a blocking worker, outside the registry locks.
        let prefix = self
            .roster
            .lock()
            .map_err(|_| Refusal::Unavailable)?
            .prefix
            .clone();
        let marked = prefix.as_deref().and_then(markers);
        let entries = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
        let mut roster = self.roster.lock().map_err(|_| Refusal::Unavailable)?;
        let ids: Vec<_> = entries
            .iter()
            .filter(|(_, e)| e.sender.is_some())
            .map(|(id, _)| id.clone())
            .collect();
        let state = roster.state(&ids, marked.as_ref()).unwrap_or("unknown");
        if let Some(old) = &roster.previous
            && old.state == state
            && old.ids == ids
        {
            return Ok(old.clone());
        }

        let stamp = random_hex(16)?;
        if stamp == "00".repeat(16) {
            return Err(Refusal::Unavailable);
        }
        let page = Snapshot { state, ids, stamp };
        roster.previous = Some(page.clone());
        Ok(page)
    }
}

#[cfg(all(test, target_os = "linux"))]
#[allow(clippy::unwrap_used, reason = "isolated lifetime fixtures")]
mod tests {
    use super::*;
    use rustix::process::{Pid, PidfdFlags, pidfd_open};

    #[test]
    fn editor_gone_before_pinning_is_an_exit_rather_than_missing_evidence() {
        let mut child = std::process::Command::new("/bin/cat")
            .env_clear()
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let pid = i32::try_from(child.id()).unwrap();
        assert!(matches!(lifetime(pid), Some(Some(_))));
        assert!(child.wait().unwrap().success());
        assert!(matches!(lifetime(pid), Some(None)));
        assert!(lifetime(0).is_none());
    }

    #[test]
    fn recycled_number_does_not_transfer_exit_or_attachment() {
        let mut child = std::process::Command::new("/bin/cat")
            .env_clear()
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let pid = i32::try_from(child.id()).unwrap();
        let pin = pidfd_open(Pid::from_child(&child), PidfdFlags::empty()).unwrap();
        let mut roster = Roster {
            prefix: Some("@fixture-".to_owned()),
            owners: BTreeMap::from([(pid, (pin, "old".to_owned()))]),
            ..Roster::default()
        };
        let row = format!(
            "Num RefCount Protocol Flags Type St Inode Path\n0: 1 0 0 1 1 42 @fixture-{pid}-123\n"
        );
        let reused = editor_pids(row.as_bytes(), "@fixture-").unwrap();
        assert_eq!(
            roster.state(&["old".into()], Some(&reused)),
            Some("running")
        );
        assert_eq!(roster.state(&[], None), None);
        assert!(child.wait().unwrap().success());
        // The exact pidfd is dead. Simulate a new editor announcing the
        // same numeric PID before it has acquired an attachment.
        assert_eq!(roster.state(&[], Some(&reused)), None);
        assert_eq!(roster.state(&["old".into()], Some(&reused)), None);
        assert_eq!(editor_pids(b"Num\npartial", "@fixture-"), None);
    }
}
