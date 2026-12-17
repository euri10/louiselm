//! Real namespace probes; privileged Session composition is checked separately.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Test fixtures assert setup and observed kernel outcomes."
)]

use super::*;
use crate::{
    launch_protocol::{STATUS_REQUEST_SCHEMA, StatusRequest},
    launch_transport::{CredentialPin, KernelCredentials, SeqpacketListener, TransportError},
    sandbox::{Backend, IdentityPlan},
};
use std::{fs, io::IoSlice, mem::MaybeUninit, os::unix::net::UnixListener, path::Path, sync::mpsc};

fn fixture() -> (tempfile::TempDir, ToolExecutor) {
    let root = tempfile::tempdir().unwrap();
    for dir in ["runtime", "home", "workspace"] {
        fs::create_dir(root.path().join(dir)).unwrap();
    }
    fs::write(root.path().join("runtime/agent"), b"measured runtime").unwrap();
    fs::write(root.path().join("home/authority"), b"private authority").unwrap();
    let bootstrap = std::env::current_exe()
        .unwrap()
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("louiselm-launch");
    assert!(
        bootstrap.exists(),
        "build louiselm-launch before running the library test alone"
    );
    let backend = BubblewrapBackend::at(Path::new("/usr/bin/bwrap"))
        .with_bootstrap(&bootstrap)
        .without_cgroup();
    let plan = ConfinementPlan {
        session_id: "test-agent".to_owned(),
        runtime_root: root.path().join("runtime"),
        executable: root.path().join("runtime/agent"),
        arguments: vec![],
        environment: BTreeMap::new(),
        home: root.path().join("home"),
        workspace: root.path().join("workspace"),
        cache: None,
        beads_replica: None,
        skill_masks: None,
        operator_profile: None,
        system_roots: default_system_roots(),
        network: NetworkPolicy::Denied,
        identity: IdentityPlan::NamespaceOnly,
        channels: vec![],
    };
    (root, ToolExecutor::new(backend, &plan).unwrap())
}

#[test]
fn tool_environment_selects_the_trusted_lua_toolchain() {
    let (_root, executor) = fixture();
    assert_eq!(executor.plan.environment["PATH"], "/usr/bin:/bin");
    assert!(!executor.plan.environment.contains_key("MINI_NVIM_PATH"));
    let (_, verifier) = executor.verification_context();
    assert_eq!(
        verifier.environment["PATH"],
        "/usr/lib/louiselm/verifier/bin:/usr/bin:/bin"
    );
    assert_eq!(
        verifier.environment["MINI_NVIM_PATH"],
        "/usr/lib/louiselm/verifier/mini.nvim"
    );
    assert_eq!(
        verifier.environment["LUA_PATH"],
        "/usr/share/lua/5.1/?.lua;/usr/share/lua/5.1/?/init.lua;;"
    );
    assert_eq!(
        verifier.environment["LUA_CPATH"],
        "/usr/lib/x86_64-linux-gnu/lua/5.1/?.so;;"
    );
}

#[test]
fn tools_keep_shared_workspace_masks_without_mounting_agent_skill_authority() {
    use crate::{
        discovery::{INVENTORY_PATH, INVENTORY_SCHEMA, Inventory},
        discovery_source::{Source, SourceKind, SourceRoot},
        registry::{MeasuredFile, RuntimePackage},
        sandbox::SkillMasks,
    };
    let (root, executor) = fixture();
    let mut agent = executor.plan.clone();
    agent.home = root.path().join("home");
    agent.runtime_root = root.path().join("runtime");
    agent.executable = agent.runtime_root.join("agent");
    fs::create_dir(agent.runtime_root.join("system-skills")).unwrap();
    let inventory = Inventory {
        schema: INVENTORY_SCHEMA.into(),
        adapter_id: "fixture".into(),
        version: "1".into(),
        runtime_id: "runtime".into(),
        executable_sha256: crate::Digest::of(b"measured runtime").hex().into(),
        sources: SourceKind::ALL
            .into_iter()
            .map(|kind| {
                let (namespace, path) = match kind {
                    SourceKind::SystemSkills => (SourceRoot::Runtime, "system-skills".into()),
                    SourceKind::RepositorySkills => {
                        (SourceRoot::Workspace, ".agents/skills".into())
                    }
                    SourceKind::ProjectInstructions => (SourceRoot::Workspace, "AGENTS.md".into()),
                    _ => (SourceRoot::Home, format!("sources/{}", kind.name())),
                };
                Source {
                    id: kind.name().into(),
                    kind,
                    root: namespace,
                    path,
                }
            })
            .collect(),
    };
    let bytes = inventory.canonical_bytes();
    fs::write(agent.runtime_root.join(INVENTORY_PATH), &bytes).unwrap();
    let runtime = RuntimePackage {
        id: "runtime".into(),
        root: agent.runtime_root.clone(),
        executable: "agent".into(),
        executable_sha256: inventory.executable_sha256,
        adapters: vec![MeasuredFile {
            path: INVENTORY_PATH.into(),
            sha256: crate::Digest::of(&bytes).hex().into(),
        }],
        version: "1".into(),
        origin: "fixture".into(),
    };
    let store = crate::Store::open(&root.path().join("empty-store")).unwrap();
    agent.skill_masks = Some(SkillMasks::prepare(&store, &runtime, &agent).unwrap());
    let tools = ToolExecutor::new(executor.backend.clone(), &agent).unwrap();
    assert!(
        tools.plan.skill_masks.is_some(),
        "a helper must not rename/recreate the shared workspace mask mountpoint"
    );
    let (_, verifier) = tools.verification_context();
    assert!(
        verifier.skill_masks.is_none(),
        "the verifier uses an independent source copy, not the Agent's mutable workspace"
    );
}

#[test]
fn privileged_confined_lua_gates_from_clean_snapshot() {
    let Some(source) = std::env::var_os("LOUISELM_LUA_SOURCE") else {
        eprintln!("skipping: offline Lua gates require the disposable launcher VM");
        return;
    };
    assert!(rustix::process::geteuid().is_root());
    let source = fs::canonicalize(source).unwrap();
    assert!(
        !source.join(".deps").exists(),
        "source must be a clean tracked archive"
    );
    let (root, executor) = fixture();
    assert!(
        std::process::Command::new("/usr/bin/cp")
            .arg("-R")
            .arg(source.join("."))
            .arg(root.path().join("workspace"))
            .status()
            .unwrap()
            .success()
    );
    let (backend, verifier) = executor.verification_context();
    assert_eq!(verifier.network, NetworkPolicy::Denied);
    let probe = format!(
        "test \"$HOME\" = '{}' && test ! -e '{}' && test -z \"$(/usr/sbin/ip route show default)\"",
        verifier.home.display(),
        root.path().join("home/authority").display()
    );
    let output = command_with_plan(&backend, &verifier, &probe, Duration::from_secs(10)).unwrap();
    assert_eq!(output.exit_code, 0, "isolation probe: {}", output.stderr);
    // Leave two minutes of the 900 s SSH watchdog for build, setup and teardown.
    let deadline = Instant::now() + Duration::from_mins(13);
    for gate in [
        "stylua --check .",
        "lua-language-server --check . --checklevel=Warning",
        "python3 scripts/test-lua-runner.py",
        "./scripts/test-lua",
        "./scripts/generate-api-appendix --check",
        "./scripts/generate-luacats --check",
        "./scripts/generate-vimdoc --check",
        "./scripts/generate-plugin-version --check",
    ] {
        let suite = gate == "./scripts/test-lua";
        let limit = if suite {
            Duration::from_mins(7)
        } else {
            Duration::from_mins(3)
        };
        let timeout = limit.min(deadline.saturating_duration_since(Instant::now()));
        assert!(
            !timeout.is_zero(),
            "verifier budget exhausted before {gate}"
        );
        let started = Instant::now();
        eprintln!("starting {gate} (limit {timeout:.2?})");
        let output = observed_lua_gate(&executor, gate, suite, timeout);
        assert!(!output.timed_out && output.exit_code == 0, "{gate} failed");
        eprintln!(
            "{gate} completed in {:.2?}\n{}",
            started.elapsed(),
            output.stdout
        );
    }
}

// Read the verifier's own cgroup outside confinement. A VM-wide count could
// attribute an unrelated process's death to this command.
fn oom_kills() -> Option<u64> {
    let membership = fs::read_to_string("/proc/self/cgroup").ok()?;
    let group = membership
        .lines()
        .find_map(|line| line.strip_prefix("0::/"))?;
    let events = fs::read_to_string(
        Path::new("/sys/fs/cgroup")
            .join(group)
            .join("memory.events"),
    )
    .ok()?;
    events
        .lines()
        .find_map(|line| line.strip_prefix("oom_kill ")?.parse().ok())
}

fn gate_outcome(output: &ToolExecutionResult, before: Option<u64>, after: Option<u64>) -> String {
    let kills = before.zip(after).and_then(|(a, b)| b.checked_sub(a));
    let cause = if output.timed_out {
        "verifier timeout"
    } else if kills.is_some_and(|n| n > 0) {
        "guest OOM kill observed"
    } else if output.exit_code < 0 {
        "monitor terminated by signal"
    } else if output.stderr.starts_with("signal ") {
        "command terminated by signal"
    } else {
        "command failed"
    };
    let count = kills.map_or_else(|| "unavailable".to_owned(), |n| n.to_string());
    format!(
        "{cause} (status {}, guest cgroup OOM kills={count}) {}",
        output.exit_code,
        output.stderr.trim_end()
    )
}

fn observed_lua_gate(
    executor: &ToolExecutor,
    gate: &str,
    report_summary: bool,
    timeout: Duration,
) -> ToolExecutionResult {
    use std::io::{Seek, SeekFrom};
    let (backend, plan) = executor.verification_context();
    fs::create_dir_all(&plan.home).unwrap();
    // Keep an open descriptor across namespace disposal. Never reopen a path
    // controlled by the candidate from the privileged test process.
    let mut log = tempfile::NamedTempFile::new_in(&plan.home).unwrap();
    let name = log.path().file_name().unwrap().to_str().unwrap();
    // A shell's $? cannot distinguish SIGKILL from an explicit exit 137.
    let mut command = format!(
        r#"log="$HOME/{name}"
/usr/bin/python3 -I -c '
import subprocess, sys
with open(sys.argv[1], "wb") as log:
    status = subprocess.call(sys.argv[2:], stdout=log, stderr=subprocess.STDOUT)
if status < 0:
    print("signal", -status, file=sys.stderr)
    sys.exit(128 - status)
sys.exit(status)
' "$log" {gate}"#
    );
    if report_summary {
        command.push_str(r#" && grep -am 1 -E 'Total number of cases:.*[1-9][0-9]*$' "$log" && grep -am 1 -F 'Fails (0) and Notes (' "$log""#);
    }
    let before = oom_kills();
    let started = Instant::now();
    let mut output =
        command_with_plan(&backend, &plan, &command, timeout).unwrap_or_else(|error| {
            panic!(
                "{gate} after {:.2?} (limit {timeout:.2?}): {error:?}",
                started.elapsed()
            )
        });
    if output.timed_out || output.exit_code != 0 {
        let after = oom_kills();
        let size = log.as_file().metadata().unwrap().len();
        let limit = u64::try_from(MAX_TOOL_OUTPUT_BYTES).unwrap();
        log.seek(SeekFrom::Start(size.saturating_sub(limit)))
            .unwrap();
        let mut bytes = Vec::new();
        log.take(limit).read_to_end(&mut bytes).unwrap();
        let tail = String::from_utf8_lossy(&bytes);
        let start = tail.ceil_char_boundary(tail.len().saturating_sub(MAX_TOOL_OUTPUT_BYTES));
        output.stdout = tail[start..].to_owned();
        eprintln!(
            "{gate} after {:.2?} (limit {timeout:.2?}): {}\nlast output:\n{}",
            started.elapsed(),
            gate_outcome(&output, before, after),
            output.stdout
        );
    }
    output
}

#[test]
fn lua_gate_timeout_retains_progress_before_tree_disposal() {
    let (_root, executor) = fixture();
    let gate = "sh -c 'printf \"%8192s\" progress; printf last-marker >&2; sleep 30'";
    let output = observed_lua_gate(&executor, gate, false, Duration::from_secs(2));
    assert!(output.timed_out);
    assert!(gate_outcome(&output, Some(0), Some(1)).starts_with("verifier timeout"));
    assert!(output.stdout.ends_with("last-marker"), "lost timeout tail");
}

#[test]
fn lua_gate_distinguishes_signal_from_matching_exit_status() {
    let (_root, executor) = fixture();
    for (gate, signalled) in [
        ("sh -c 'printf last-marker; kill -KILL $$'", true),
        ("sh -c 'printf last-marker; exit 137'", false),
    ] {
        let output = observed_lua_gate(&executor, gate, false, Duration::from_secs(10));
        assert!(!output.timed_out);
        assert_eq!(output.exit_code, 137);
        assert_eq!(output.stdout, "last-marker");
        assert_eq!(output.stderr.contains("signal 9"), signalled);
        assert!(gate_outcome(&output, Some(3), Some(4)).starts_with("guest OOM kill observed"));
        assert_eq!(
            gate_outcome(&output, Some(3), Some(3)).starts_with("command terminated by signal"),
            signalled
        );
        assert!(gate_outcome(&output, None, Some(3)).contains("unavailable"));
    }
}

#[test]
fn lua_gate_failure_report_survives_long_progress() {
    let (_root, executor) = fixture();
    let failure = "FAIL: tests/fixture_spec.lua:1: expected true, got false";
    let gate =
        format!("sh -c 'printf \"%8192s\\n\" progress; printf \"{failure}\\n\" >&2; exit 7'");
    let output = observed_lua_gate(&executor, &gate, false, Duration::from_secs(10));
    assert_eq!(output.exit_code, 7);
    assert!(!output.timed_out);
    assert!(output.stdout.len() <= MAX_TOOL_OUTPUT_BYTES);
    assert!(
        output.stdout.contains(failure),
        "failure report was clipped"
    );
    assert!(!output.truncated);
    assert_eq!(output.stderr, "");

    let output = observed_lua_gate(
        &executor,
        "sh -c 'printf success; printf diagnostic >&2'",
        false,
        Duration::from_secs(10),
    );
    assert_eq!(output.exit_code, 0);
    assert!(!output.timed_out && !output.truncated);
    assert_eq!(output.stdout, "");
    assert_eq!(output.stderr, "");
}

#[test]
fn lua_gate_success_requires_and_reports_the_completed_summary() {
    let (_root, executor) = fixture();
    let gate = "printf 'Total number of cases: 2\\nFails (0) and Notes (0)\\n'";
    let output = observed_lua_gate(&executor, gate, true, Duration::from_secs(10));
    assert_eq!(output.exit_code, 0);
    assert!(output.stdout.contains("Total number of cases: 2"));
    assert!(output.stdout.contains("Fails (0) and Notes (0)"));

    let gate = "printf 'Total number of cases: 2\\n'";
    let output = observed_lua_gate(&executor, gate, true, Duration::from_secs(10));
    assert_ne!(output.exit_code, 0, "a missing final report is not success");

    let gate = "printf 'Total number of cases: 0\\nFails (0) and Notes (0)\\n'";
    let output = observed_lua_gate(&executor, gate, true, Duration::from_secs(10));
    assert_ne!(output.exit_code, 0, "an empty test run is not success");
}

fn command(
    executor: &ToolExecutor,
    command: &str,
    timeout: Duration,
) -> Result<ToolExecutionResult, SupervisorError> {
    command_with_plan(&executor.backend, &executor.plan, command, timeout)
}

fn command_with_plan(
    backend: &BubblewrapBackend,
    source: &ConfinementPlan,
    command: &str,
    timeout: Duration,
) -> Result<ToolExecutionResult, SupervisorError> {
    let mut plan = source.clone();
    plan.session_id = "tool-test".to_owned();
    plan.arguments = vec!["-c".to_owned(), command.to_owned()];
    run(
        backend,
        &plan,
        timeout,
        &AtomicBool::new(false),
        || Ok(true),
        |prepared| {
            let tracing = std::env::var_os("LOUISELM_TEST_CLEANUP_TRACE").is_some()
                && command == "(sleep 1; touch escaped) & sleep 10";
            let snapshot = tracing
                .then(|| cleanup_snapshot(prepared.monitor_pid(), prepared.sandbox_leader_pid()));
            prepared.start().map_err(|error| {
                if let Some(snapshot) = snapshot {
                    snapshot.report("start", &error);
                }
                super::super::system::map_sandbox(error)
            })
        },
    )
}

pub(super) struct CleanupSnapshot {
    processes: Vec<(u32, std::os::fd::OwnedFd)>,
    observations: Vec<String>,
}

pub(super) fn cleanup_snapshot(monitor: u32, leader: Option<u32>) -> CleanupSnapshot {
    use rustix::process::{Pid, PidfdFlags, pidfd_open};

    let mut processes = Vec::new();
    let mut observations = Vec::new();
    let mut pending = vec![(monitor, None)];
    let mut visited = std::collections::BTreeSet::new();
    while let Some((pid, expected_parent)) = pending.pop() {
        if !visited.insert(pid) {
            continue;
        }
        if visited.len() > 32 {
            observations.push("process snapshot reached its limit".to_owned());
            break;
        }
        let pin = i32::try_from(pid)
            .ok()
            .and_then(Pid::from_raw)
            .ok_or_else(|| "invalid pid".to_owned())
            .and_then(|pid| pidfd_open(pid, PidfdFlags::empty()).map_err(|e| e.to_string()));
        let pin = match pin {
            Ok(pin) => pin,
            Err(error) => {
                observations.push(format!("pin {pid}: {error}"));
                continue;
            }
        };
        let read_children = || -> std::io::Result<Vec<u32>> {
            if !snapshot_events(&pin)?.is_empty() {
                return Err(std::io::Error::other("process exited before observation"));
            }
            let status = fs::read_to_string(format!("/proc/{pid}/status"))?;
            let parent = status
                .lines()
                .find_map(|line| line.strip_prefix("PPid:"))
                .and_then(|value| value.trim().parse::<u32>().ok());
            if expected_parent.is_some() && parent != expected_parent {
                return Err(std::io::Error::other("parent changed during observation"));
            }
            let children = fs::read_to_string(format!("/proc/{pid}/task/{pid}/children"))?
                .split_whitespace()
                .map(|child| child.parse::<u32>().map_err(std::io::Error::other))
                .collect::<std::io::Result<Vec<_>>>()?;
            if !snapshot_events(&pin)?.is_empty() {
                return Err(std::io::Error::other("process exited during observation"));
            }
            Ok(children)
        };
        match read_children() {
            Ok(children) => {
                pending.extend(children.into_iter().map(|child| (child, Some(pid))));
                processes.push((pid, pin));
            }
            Err(error) => observations.push(format!("children {pid}: {error}")),
        }
    }
    observations.push(format!("namespace leader: {leader:?}"));
    CleanupSnapshot {
        processes,
        observations,
    }
}

fn snapshot_events(pin: &std::os::fd::OwnedFd) -> std::io::Result<rustix::event::PollFlags> {
    use rustix::event::{PollFd, PollFlags, Timespec, poll};
    let mut fds = [PollFd::new(pin, PollFlags::IN)];
    poll(&mut fds, Some(&Timespec::default()))?;
    Ok(fds[0].revents())
}

impl CleanupSnapshot {
    pub(super) fn report(&self, phase: &str, error: &crate::sandbox::SandboxError) {
        eprintln!(
            "tool {phase} failed: {error}; snapshot: {:?}",
            self.observations
        );
        for (pid, pin) in &self.processes {
            eprintln!("pinned process {pid}: events={:?}", snapshot_events(pin));
        }
    }
}

#[test]
fn tools_and_verifier_resolve_only_sandbox_localhost() {
    let (root, executor) = fixture();
    fs::write(
        root.path().join("workspace/localhost.py"),
        r"
import errno, os, pathlib, socket

assert {item[4][0] for item in socket.getaddrinfo('localhost', 80, socket.AF_INET)} == {'127.0.0.1'}
assert {item[4][0] for item in socket.getaddrinfo('localhost', 80, socket.AF_INET6)} == {'::1'}
for name, expected in [('/etc/hosts', '127.0.0.1 localhost\n::1 localhost\n'),
                       ('/etc/nsswitch.conf', 'hosts: files\n')]:
    assert pathlib.Path(name).read_text() == expected
    try:
        with open(name, 'w'):
            raise AssertionError('local resolver configuration is writable')
    except OSError as error:
        assert error.errno == errno.EROFS, error
    try:
        os.unlink(name)
    except OSError as error:
        assert error.errno == errno.EBUSY, error
    else:
        raise AssertionError('local resolver mount can be removed')
assert not pathlib.Path('/etc/resolv.conf').exists()
try:
    socket.getaddrinfo('not-localhost.invalid', 80)
except socket.gaierror as error:
    assert error.errno == socket.EAI_NONAME, error
else:
    raise AssertionError('non-local hostname resolved')
assert [name for _, name in socket.if_nameindex()] == ['lo']
assert len(pathlib.Path('/proc/net/route').read_text().splitlines()) == 1
fds = os.listdir('/proc/self/fd')
assert {fd for fd in fds if os.path.exists('/proc/self/fd/' + fd)} == {'0', '1', '2'}
with socket.socket() as listener:
    listener.bind(('127.0.0.1', 0))
    listener.listen(1)
    with socket.create_connection(('localhost', listener.getsockname()[1]), timeout=1) as client:
        with listener.accept()[0] as peer:
            client.sendall(b'local')
            assert peer.recv(5) == b'local'
with socket.socket() as external:
    external.settimeout(1)
    try:
        external.connect(('192.0.2.1', 9))
    except OSError as error:
        assert error.errno == errno.ENETUNREACH, error
    else:
        raise AssertionError('external network is reachable')
print('local-only')
",
    )
    .unwrap();
    let (backend, verifier) = executor.verification_context();
    for plan in [&executor.plan, &verifier] {
        let output = command_with_plan(
            &backend,
            plan,
            "exec python3 localhost.py",
            Duration::from_secs(10),
        )
        .unwrap();
        assert_eq!(output.exit_code, 0, "{}", output.stderr);
        assert!(!output.timed_out);
        assert_eq!(output.stdout, "local-only\n");
    }
}

#[test]
fn tool_tracker_environment_comes_only_from_the_launcher_replica() {
    let (root, executor) = fixture();
    assert!(!executor.plan.environment.contains_key("BEADS_DIR"));
    let mut agent = executor.plan.clone();
    agent.runtime_root = root.path().join("runtime");
    agent.home = root.path().join("home");
    let replica = root.path().join("beads-replica");
    agent.beads_replica = Some(replica.clone());
    agent
        .environment
        .insert("BEADS_DIR".into(), "/untrusted".into());
    let tool = ToolExecutor::new(executor.backend.clone(), &agent).unwrap();
    assert_eq!(tool.plan.beads_replica, Some(replica.clone()));
    assert_eq!(
        tool.plan.environment["BEADS_DIR"],
        replica.join("current/.beads").display().to_string()
    );
}

#[test]
fn hostile_tool_cannot_reach_agent_files_memory_or_private_socket() {
    let (root, executor) = fixture();
    let private = root.path().join("home/private.sock");
    let _socket = UnixListener::bind(&private).unwrap();
    assert!(fs::read(root.path().join("home/authority")).is_ok());
    assert!(fs::read_link(format!("/proc/{}/exe", std::process::id())).is_ok());
    fs::write(
        root.path().join("workspace/probe.py"),
        format!(
            r"
import ctypes, os, socket
private = {private:?}
for path in [{home:?}, {runtime:?}, '/proc/{pid}/mem', '/proc/{pid}/root']:
    for flags in [os.O_RDONLY, os.O_WRONLY]:
        try:
            fd = os.open(path, flags)
        except OSError:
            pass
        else:
            os.close(fd)
            raise AssertionError('Agent state was exposed')
try:
    os.kill({pid}, 0)
except OSError:
    pass
else:
    raise AssertionError('Agent is visible in tool PID namespace')
libc = ctypes.CDLL(None, use_errno=True)
assert libc.ptrace(16, {pid}, 0, 0) == -1
s = socket.socket(socket.AF_UNIX)
try:
    s.connect(private)
except OSError:
    pass
else:
    raise AssertionError('private socket was reachable')
assert not os.path.exists('/tmp/louiselm-capability.sock')
open('permitted', 'w').write('workspace-only')
print('denied')
",
            private = private.to_string_lossy(),
            home = root.path().join("home/authority").to_string_lossy(),
            runtime = root.path().join("runtime/agent").to_string_lossy(),
            pid = std::process::id()
        ),
    )
    .unwrap();
    let output = command(&executor, "python3 probe.py", Duration::from_secs(5)).unwrap();
    assert_eq!(output.exit_code, 0, "{}", output.stderr);
    assert_eq!(output.stdout, "denied\n");
    assert_eq!(
        fs::read_to_string(root.path().join("workspace/permitted")).unwrap(),
        "workspace-only"
    );
    assert_eq!(
        fs::read(root.path().join("home/authority")).unwrap(),
        b"private authority"
    );
    assert_eq!(
        fs::read(root.path().join("runtime/agent")).unwrap(),
        b"measured runtime"
    );
}

#[test]
fn tool_output_and_descendant_lifetime_are_bounded() {
    let (root, executor) = fixture();
    let output = command(&executor, "yes x", Duration::from_millis(400)).unwrap();
    assert!(output.timed_out && output.truncated);
    assert!(output.stdout.len() <= MAX_TOOL_OUTPUT_BYTES);
    let output = command(
        &executor,
        "(sleep 1; touch escaped) & sleep 10",
        Duration::from_millis(300),
    )
    .unwrap();
    assert!(output.timed_out);
    thread::sleep(Duration::from_millis(1_100));
    assert!(!root.path().join("workspace/escaped").exists());
}

#[test]
fn cleanup_trace_distinguishes_dead_descendants_from_an_unreaped_leader() {
    use rustix::{
        event::PollFlags,
        process::{Pid, PidfdFlags, Signal, pidfd_open, pidfd_send_signal},
    };

    struct SessionGuard(SandboxedSession);
    impl Drop for SessionGuard {
        fn drop(&mut self) {
            // A failing assertion must still attempt to dispose the owned tree.
            let _ = self.0.dispose();
        }
    }
    struct ResumeMonitor(std::os::fd::OwnedFd);
    impl Drop for ResumeMonitor {
        fn drop(&mut self) {
            let _ = pidfd_send_signal(&self.0, Signal::CONT);
        }
    }

    let (root, executor) = fixture();
    let mut plan = executor.plan.clone();
    plan.session_id = "trace-cleanup-test".to_owned();
    plan.arguments = vec!["-c".to_owned(), "sleep 30 & touch ready; wait".to_owned()];
    let mut session = SessionGuard(executor.backend.spawn(&plan).unwrap());
    let monitor = session.0.monitor_pid();
    let leader = session.0.sandbox_leader_pid().unwrap();
    let monitor_pid = Pid::from_raw(i32::try_from(monitor).unwrap()).unwrap();
    let resume = ResumeMonitor(pidfd_open(monitor_pid, PidfdFlags::empty()).unwrap());
    let deadline = Instant::now() + Duration::from_secs(5);
    while !root.path().join("workspace/ready").exists() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(5));
    }
    assert!(root.path().join("workspace/ready").exists());
    let snapshot = cleanup_snapshot(monitor, Some(leader));
    assert!(
        snapshot.processes.len() >= 4,
        "expected monitor, init, shell, and child"
    );
    pidfd_send_signal(&resume.0, Signal::STOP).unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let status = fs::read_to_string(format!("/proc/{monitor}/status")).unwrap();
        if status.lines().any(|line| line.starts_with("State:\tT")) {
            break;
        }
        assert!(Instant::now() < deadline, "monitor did not stop");
        thread::sleep(Duration::from_millis(5));
    }
    let error = session.0.dispose().unwrap_err();
    snapshot.report("disposal", &error);
    let events: Vec<_> = snapshot
        .processes
        .iter()
        .map(|(pid, pin)| (*pid, snapshot_events(pin).unwrap()))
        .collect();
    drop(resume);
    let cleanup = session.0.dispose();

    assert!(matches!(
        error,
        crate::sandbox::SandboxError::CleanupUnproven { .. }
    ));
    assert_eq!(cleanup.unwrap().survivors, 0);
    assert!(
        !events
            .iter()
            .find(|(pid, _)| *pid == monitor)
            .unwrap()
            .1
            .contains(PollFlags::IN)
    );
    let leader_events = events.iter().find(|(pid, _)| *pid == leader).unwrap().1;
    assert!(leader_events.contains(PollFlags::IN));
    assert!(!leader_events.contains(PollFlags::HUP));
    for (pid, state) in events {
        if pid != monitor {
            assert!(
                state.contains(PollFlags::IN),
                "descendant {pid} is still running"
            );
        }
    }
}

#[test]
fn preparation_deadline_is_not_an_identity_rejection() {
    let (root, executor) = fixture();
    let mut plan = executor.plan.clone();
    plan.session_id = "expired-tool".to_owned();
    plan.arguments = vec!["-c".to_owned(), "touch should-not-exist".to_owned()];
    let started = AtomicBool::new(false);
    let error = run(
        &executor.backend,
        &plan,
        Duration::ZERO,
        &AtomicBool::new(false),
        || Ok(true),
        |prepared| {
            started.store(true, Ordering::Release);
            prepared.start().map_err(super::super::system::map_sandbox)
        },
    )
    .unwrap_err();
    assert_eq!(error, SupervisorError::ToolDeadlineExpired);
    assert_eq!(
        error.to_string(),
        "tool execution deadline expired before start"
    );
    assert!(!started.load(Ordering::Acquire));
    assert!(!root.path().join("workspace/should-not-exist").exists());
}

#[test]
fn expired_preparation_does_not_hide_invalid_identity() {
    let (_root, executor) = fixture();
    for ready in [Ok(false), Err(SupervisorError::AgentIdentityRejected)] {
        assert_eq!(
            run(
                &executor.backend,
                &executor.plan,
                Duration::ZERO,
                &AtomicBool::new(false),
                || ready.clone(),
                |_| panic!("an unauthenticated tool must not start"),
            ),
            Err(SupervisorError::AgentIdentityRejected)
        );
    }
}

#[test]
fn cancelled_start_never_executes_repository_code() {
    let (root, executor) = fixture();
    let mut plan = executor.plan.clone();
    plan.session_id = "cancelled-tool".to_owned();
    plan.arguments = vec!["-c".to_owned(), "touch should-not-exist".to_owned()];
    assert_eq!(
        run(
            &executor.backend,
            &plan,
            Duration::from_secs(5),
            &AtomicBool::new(true),
            || Ok(true),
            |prepared| prepared.start().map_err(super::super::system::map_sandbox)
        ),
        Err(SupervisorError::AgentIdentityRejected)
    );
    assert!(!root.path().join("workspace/should-not-exist").exists());
}

#[test]
fn failed_tool_cleanup_remains_failed_on_repeated_disposal() {
    let (_root, mut executor) = fixture();
    executor.worker = Some(thread::spawn(|| Err(SupervisorError::CleanupUnproven)));
    assert_eq!(executor.cancel(), Err(SupervisorError::CleanupUnproven));
    assert_eq!(executor.dispose(), Err(SupervisorError::CleanupUnproven));
    assert_eq!(executor.dispose(), Err(SupervisorError::CleanupUnproven));
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "One descriptor-authority scenario preserves the causal positive control, SCM_RIGHTS transfer, descendant denial and direct-connection denial."
)]
fn passed_agent_descriptor_and_direct_tool_connection_have_no_authority() {
    use rustix::net::{
        AddressFamily, SendAncillaryBuffer, SendAncillaryMessage, SendFlags, SocketAddrUnix,
        SocketFlags, SocketType, connect, send, sendmsg, socket_with,
    };
    for descendant in [false, true] {
        let (root, executor) = fixture();
        let path = root.path().join("workspace/capability.sock");
        let listener = SeqpacketListener::bind(&path).unwrap();
        let credentials = KernelCredentials {
            pid: std::process::id(),
            uid: rustix::process::getuid().as_raw(),
            gid: rustix::process::getgid().as_raw(),
        };
        let (accepted_tx, accepted_rx) = mpsc::channel();
        listener
            .accept(
                CredentialPin::Process(credentials),
                Box::new(move |result| {
                    accepted_tx.send(result).unwrap();
                }),
            )
            .unwrap();
        let peer = socket_with(
            AddressFamily::UNIX,
            SocketType::SEQPACKET,
            SocketFlags::CLOEXEC,
            None,
        )
        .unwrap();
        connect(&peer, &SocketAddrUnix::new(&path).unwrap()).unwrap();
        let server = accepted_rx
            .recv_timeout(Duration::from_secs(3))
            .unwrap()
            .unwrap();
        let bytes = StatusRequest {
            schema: STATUS_REQUEST_SCHEMA.to_owned(),
            protocol_version: 1,
            request_id: "probe".to_owned(),
            session_id: "session".to_owned(),
            run_id: "run".to_owned(),
        }
        .canonical_bytes();
        // Positive control: the actual owning process may send on this descriptor.
        let (received_tx, received_rx) = mpsc::channel();
        server
            .receive(Box::new(move |result| {
                received_tx.send(result).unwrap();
            }))
            .unwrap();
        send(&peer, &bytes, SendFlags::NOSIGNAL).unwrap();
        assert_eq!(
            received_rx
                .recv_timeout(Duration::from_secs(3))
                .unwrap()
                .unwrap()
                .bytes,
            bytes
        );

        let transfer = UnixListener::bind(root.path().join("workspace/transfer.sock")).unwrap();
        transfer.set_nonblocking(true).unwrap();
        let rights_worker = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(5);
            let stream = loop {
                match transfer.accept() {
                    Ok((stream, _)) => break stream,
                    Err(error)
                        if error.kind() == io::ErrorKind::WouldBlock
                            && Instant::now() < deadline =>
                    {
                        thread::sleep(Duration::from_millis(5));
                    }
                    result => panic!("tool never requested passed descriptor: {result:?}"),
                }
            };
            let descriptors = [peer.as_fd()];
            let mut storage = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(1))];
            let mut ancillary = SendAncillaryBuffer::new(&mut storage);
            assert!(ancillary.push(SendAncillaryMessage::ScmRights(&descriptors)));
            sendmsg(
                &stream,
                &[IoSlice::new(b"fd")],
                &mut ancillary,
                SendFlags::NOSIGNAL,
            )
            .unwrap();
        });
        fs::write(root.path().join("workspace/packet"), &bytes).unwrap();
        fs::write(
            root.path().join("workspace/send.py"),
            format!(
                r"
import array, os, socket
s = socket.socket(socket.AF_UNIX)
s.connect('transfer.sock')
_, control, _, _ = s.recvmsg(2, socket.CMSG_SPACE(4))
fds = array.array('i')
fds.frombytes(control[0][2][:4])
cap = socket.socket(fileno=fds[0])
packet = open('packet', 'rb').read()
if {descendant}:
    child = os.fork()
    if child:
        assert os.waitpid(child, 0)[1] == 0
    else:
        cap.send(packet)
        os._exit(0)
else:
    cap.send(packet)
",
                descendant = if descendant { "True" } else { "False" }
            ),
        )
        .unwrap();
        let (denied_tx, denied_rx) = mpsc::channel();
        server
            .receive(Box::new(move |result| {
                denied_tx.send(result).unwrap();
            }))
            .unwrap();
        let output = command(&executor, "python3 send.py", Duration::from_secs(5)).unwrap();
        rights_worker.join().unwrap();
        assert_eq!(output.exit_code, 0, "{}", output.stderr);
        assert!(matches!(
            denied_rx.recv_timeout(Duration::from_secs(3)).unwrap(),
            Err(TransportError::MessageCredentialsMismatch { .. })
        ));

        let (direct_tx, direct_rx) = mpsc::channel();
        listener
            .accept(
                CredentialPin::Process(credentials),
                Box::new(move |result| {
                    direct_tx.send(result).unwrap();
                }),
            )
            .unwrap();
        let output = command(&executor, "python3 -c 'import socket; s=socket.socket(socket.AF_UNIX,socket.SOCK_SEQPACKET); s.connect(\"capability.sock\")'", Duration::from_secs(5)).unwrap();
        assert_eq!(output.exit_code, 0, "{}", output.stderr);
        assert!(matches!(
            direct_rx.recv_timeout(Duration::from_secs(3)).unwrap(),
            Err(TransportError::PeerCredentialsMismatch { .. })
        ));
        listener.close();
    }
}
