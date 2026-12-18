//! Terminal receipts do not prove that the outer privileged launchers exited.

use rustix::io::Errno;
use std::{
    fs, io,
    os::unix::fs::MetadataExt,
    path::Path,
    thread,
    time::{Duration, Instant},
};

fn identity(path: &Path) -> io::Result<(u64, u64)> {
    fs::metadata(path).map(|metadata| (metadata.dev(), metadata.ino()))
}

pub(super) fn assert_exited(previous_maps: &[u32]) {
    let launcher = identity(Path::new(
        "/usr/local/lib/louiselm/current/bin/louiselm-launch",
    ))
    .expect("fixture launcher is installed");
    let sudo = identity(Path::new("/usr/bin/sudo")).expect("fixture sudo is installed");
    let state =
        identity(Path::new("/var/lib/louiselm/broker")).expect("fixture broker state is present");
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let mut retained = Vec::new();
        for entry in fs::read_dir("/proc").unwrap() {
            let entry = entry.unwrap();
            let name = entry.file_name();
            let Ok(pid) = name.to_string_lossy().parse::<u32>() else {
                continue;
            };
            let comm = fs::read_to_string(entry.path().join("comm"));
            if retain_process(pid, comm, || {
                // Each fixture has private installation and state mounts. A system
                // sudo executable alone must never select another fixture's process.
                let executable = identity(&entry.path().join("exe"))?;
                if executable != launcher && executable != sudo {
                    return Ok(false);
                }
                Ok(identity(&entry.path().join("root/var/lib/louiselm/broker"))? == state)
            }) {
                retained.push(pid);
            }
        }
        if retained.is_empty() {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "fixture returned terminal receipts with live launcher wrappers: {retained:?}"
        );
        thread::sleep(Duration::from_millis(5));
    }
    let maps = super::guard_cleanup::policy_maps()
        .into_iter()
        .filter(|id| !previous_maps.contains(id))
        .collect::<Vec<_>>();
    super::guard_cleanup::assert_released(&maps);
}

// Opening a missing proc file gives ENOENT. An already-open file can
// instead report ESRCH when the process exits before the read.
fn process_gone(error: &io::Error) -> bool {
    error.kind() == io::ErrorKind::NotFound
        || error.raw_os_error() == Some(Errno::SRCH.raw_os_error())
}

fn retain_process(
    pid: u32,
    comm: io::Result<String>,
    belongs: impl FnOnce() -> io::Result<bool>,
) -> bool {
    let comm = match comm {
        Ok(comm) => comm,
        Err(error) if process_gone(&error) => return false,
        Err(error) => panic!("fixture process name unavailable for {pid}: {error}"),
    };
    if !matches!(comm.trim_end(), "louiselm-launch" | "sudo") {
        return false;
    }
    match belongs() {
        Ok(owned) => owned,
        Err(error) if process_gone(&error) => false,
        // A relevant process in a credential transition is unresolved,
        // not dead. Keep probing; never count denied inspection as exit.
        Err(error) if error.kind() == io::ErrorKind::PermissionDenied => true,
        Err(error) => panic!("fixture process identity unavailable for {pid}: {error}"),
    }
}

#[test]
fn only_owned_or_unresolved_wrappers_hold_cleanup() {
    for name in ["louiselm-launch\n", "sudo\n"] {
        let comm = || Ok(name.to_owned());
        assert!(retain_process(1, comm(), || Ok(true)));
        assert!(!retain_process(1, comm(), || Ok(false)));
        assert!(retain_process(1, comm(), || Err(Errno::ACCESS.into())));
        assert!(!retain_process(1, comm(), || Err(Errno::NOENT.into())));
    }
    assert!(!retain_process(1, Ok("other".into()), || unreachable!()));
    assert!(!retain_process(
        1,
        Err(Errno::NOENT.into()),
        || unreachable!()
    ));
}

#[test]
#[should_panic(expected = "fixture process name unavailable for 1:")]
fn denied_name_fails_cleanup() {
    retain_process(1, Err(Errno::ACCESS.into()), || unreachable!());
}

#[test]
#[should_panic(expected = "fixture process name unavailable for 1:")]
fn name_io_error_fails_cleanup() {
    retain_process(1, Err(Errno::IO.into()), || unreachable!());
}

#[test]
#[should_panic(expected = "fixture process identity unavailable for 1:")]
fn identity_io_error_fails_cleanup() {
    retain_process(1, Ok("sudo".into()), || Err(Errno::IO.into()));
}

#[test]
fn exit_between_comm_open_and_read_is_already_gone() {
    use std::process::{Command, Stdio};

    // cat waits for EOF. Child::wait closes its stdin and reaps it before
    // we read the already-open proc file, forcing ESRCH instead of ENOENT.
    let mut child = Command::new("/bin/cat")
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    let pid = child.id();
    let comm = fs::File::open(format!("/proc/{pid}/comm"));
    assert!(child.wait().unwrap().success());
    let read = io::read_to_string(comm.unwrap());
    assert_eq!(
        read.as_ref().unwrap_err().raw_os_error(),
        Some(Errno::SRCH.raw_os_error())
    );
    assert!(!retain_process(pid, read, || unreachable!()));
}

#[test]
fn exit_during_wrapper_identification_is_already_gone() {
    for name in ["louiselm-launch", "sudo"] {
        assert!(!retain_process(1, Ok(name.into()), || Err(
            Errno::SRCH.into()
        )));
    }
}
