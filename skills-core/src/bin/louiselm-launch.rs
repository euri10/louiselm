//! Privileged Session launcher command-line entrypoint.

use clap::Parser;
#[path = "launch/arguments.rs"]
mod arguments;
use arguments::{Cli, Command};

use std::{
    ffi::OsStr,
    fs::File,
    io::{self, BufReader, Read},
    os::fd::AsFd,
    path::Path,
    process::ExitCode,
    sync::{Arc, mpsc},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use louiselm_skills::{
    launch_supervisor::{
        InstalledLaunchSigner, LaunchSigner, LaunchSupervisor, RelayStdio, SYSTEM_REGISTRY_ROOT,
        SYSTEM_SESSIONS_ROOT, SupervisorError, SystemLaunchPlatform, connect_control_broker,
        read_launch_frame,
    },
    launcher_install::{LauncherConfig, LauncherPaths, runtime_config_with_deadline},
    registry::Registry,
    release,
    sandbox::bootstrap,
};

const BROKER_TIMEOUT: Duration = Duration::from_secs(5);
const BROKER_TRANSACTION_TIMEOUT: Duration = Duration::from_secs(30);
// Only initial authorization includes the bounded 10s/20s tracker steps.
const BROKER_AUTHORIZATION_TIMEOUT: Duration = Duration::from_secs(40);

fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os().collect();
    let command = match Cli::try_parse_from(&args) {
        Ok(cli) => cli.command,
        Err(error) if error.kind() == clap::error::ErrorKind::DisplayHelp => {
            return if error.print().is_ok() {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            };
        }
        Err(_) => {
            let message = if args.len() > 2 {
                "unexpected arguments"
            } else {
                "invalid launcher command; see --help"
            };
            eprintln!("louiselm-launch: {message}");
            return ExitCode::FAILURE;
        }
    };
    let result = match command {
        Command::Bootstrap { arguments } => {
            // The inherited-capability bootstrap is never granted by sudoers.
            if bootstrap::run(&arguments).is_ok() {
                return ExitCode::SUCCESS;
            }
            eprintln!("louiselm-launch: sandbox bootstrap failed");
            return ExitCode::FAILURE;
        }
        Command::Run => run(),
        Command::Prepare => preparation(),
        Command::Certify => certification(false),
        Command::Cleanup => cleanup(),
        Command::DeliverFailedLaunch => deliver_failed_launch(),
        Command::RecoverArm { authorization_id } => consumed_recovery(&authorization_id, false),
        Command::RecoverComplete { authorization_id } => consumed_recovery(&authorization_id, true),
        Command::RecoverInspect { authorization_id } => inspect_recovery(&authorization_id),
        Command::SenderGuardObject => {
            use std::io::Write;
            io::stdout()
                .lock()
                .write_all(louiselm_skills::launch_supervisor::SENDER_GUARD_OBJECT)
                .map(|()| 0)
                .map_err(|_| "Sender guard artifact output failed")
        }
        Command::ConformanceWorker => certification(true),
        Command::ConformanceProbe => louiselm_skills::conformance::installed::serve_probe()
            .map(|()| 0)
            .map_err(|_| "probe failed"),
        Command::ConformanceGuardProbe => {
            louiselm_skills::conformance::installed::serve_guard_probe()
                .map(|()| 0)
                .map_err(|_| "guard probe failed")
        }
    };
    match result {
        Ok(code) => u8::try_from(code).map_or(ExitCode::FAILURE, ExitCode::from),
        Err(message) => {
            eprintln!("louiselm-launch: {message}");
            ExitCode::FAILURE
        }
    }
}

fn cleanup() -> Result<i32, &'static str> {
    use std::io::Write;
    let (_, config) = authority(false)?;
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|elapsed| elapsed.as_millis().try_into().ok())
        .ok_or("system clock unavailable")?;
    let report = louiselm_skills::workspace::retention::cleanup_expired(
        (config.broker_uid, config.broker_gid),
        now_ms,
    )
    .map_err(|_| "workspace cleanup refused; retained storage requires inspection")?;
    let bytes = serde_json::to_vec(&report).map_err(|_| "cleanup report unavailable")?;
    io::stdout()
        .lock()
        .write_all(&bytes)
        .map_err(|_| "cleanup output unavailable")?;
    Ok(i32::from(report.failed != 0))
}

fn deliver_failed_launch() -> Result<i32, &'static str> {
    use std::io::Write;
    let (paths, config) = authority(true)?;
    let mut input = Vec::new();
    io::stdin()
        .lock()
        .take(130)
        .read_to_end(&mut input)
        .map_err(|_| "original Session id input unavailable")?;
    let session_id = failed_launch_subject(&input)?;
    let ack = louiselm_skills::launcher_install::startup_receipts::deliver_failed_launch(
        &paths,
        config.operator_uid,
        session_id,
    )
    .map_err(|error| {
        eprintln!("louiselm-launch: {error}");
        "failed-launch delivery unconfirmed; preserve exact evidence"
    })?;
    io::stdout()
        .lock()
        .write_all(&ack.canonical_bytes())
        .map_err(|_| "delivery acknowledgement output unavailable; retry exact saved evidence")?;
    Ok(0)
}

fn failed_launch_subject(input: &[u8]) -> Result<&str, &'static str> {
    let invalid = "one bounded original Session id line is required";
    let bytes = input.strip_suffix(b"\n").ok_or(invalid)?;
    if bytes.len() > louiselm_skills::launch_protocol::MAX_IDENTIFIER_BYTES {
        return Err(invalid);
    }
    let subject = std::str::from_utf8(bytes).map_err(|_| invalid)?;
    louiselm_skills::broker::operator::validate_subject(subject).map_err(|_| invalid)?;
    Ok(subject)
}

fn consumed_recovery(id: &str, complete: bool) -> Result<i32, &'static str> {
    use louiselm_skills::launcher_install::consumed_recovery::{self, RecoveryError};
    let (paths, config) = authority(true)?;
    let result = if complete {
        consumed_recovery::complete(&paths, config.operator_uid, id)
            .and_then(|proof| serde_json::to_vec(&proof).map_err(|_| RecoveryError::Conflict))
    } else {
        consumed_recovery::arm(&paths, config.operator_uid, id)
            .and_then(|arm| serde_json::to_vec(&arm).map_err(|_| RecoveryError::Conflict))
    };
    recovery_output(result)
}

fn inspect_recovery(id: &str) -> Result<i32, &'static str> {
    use louiselm_skills::launcher_install::consumed_recovery::{self, RecoveryError};
    let (paths, config) = authority(true)?;
    recovery_output(
        consumed_recovery::inspect(&paths, config.operator_uid, id).and_then(|inspection| {
            serde_json::to_vec(&inspection).map_err(|_| RecoveryError::Conflict)
        }),
    )
}

fn recovery_output(
    result: Result<Vec<u8>, louiselm_skills::launcher_install::consumed_recovery::RecoveryError>,
) -> Result<i32, &'static str> {
    use louiselm_skills::{
        broker::operator::InspectError, launcher_install::consumed_recovery::RecoveryError,
    };
    use std::io::Write;
    let bytes = result.map_err(|error| match error {
        RecoveryError::NotArmed => "arm this exact authorization before rebooting",
        RecoveryError::RebootRequired => "reboot required after arming; reservation retained",
        RecoveryError::Conflict => "recovery binding conflict; inspect preserved evidence",
        RecoveryError::Busy => "recovery owner is busy; reservation retained",
        RecoveryError::Installation(_) => "recovery installation or durability unavailable; retain evidence and retry the same authorization",
        RecoveryError::Broker(InspectError::UnknownSession) => "unknown consumed authorization; check the authorization ID",
        RecoveryError::Broker(InspectError::InvalidRequest) => "invalid or conflicting recovery evidence; preserve the original history",
        RecoveryError::Broker(InspectError::StatusUnavailable | InspectError::StagingEnospc) => "recovery history or proof unavailable; inspect preserved evidence",
        RecoveryError::Broker(InspectError::AuthenticationRefused) => "recovery authentication refused; use the configured operator and broker",
        RecoveryError::Broker(InspectError::BrokerUnavailable) => "recovery broker unavailable; check the broker service",
    })?;
    io::stdout()
        .lock()
        .write_all(&bytes)
        .map_err(|_| "recovery output unavailable; retry the same authorization")?;
    Ok(0)
}

fn authority(operator_required: bool) -> Result<(LauncherPaths, LauncherConfig), &'static str> {
    if !rustix::process::geteuid().is_root() {
        return Err("root launcher authority required");
    }
    let running = release::running_identity();
    if !running.verified
        || running
            .executable
            .as_deref()
            .and_then(|path| Path::new(path).file_name())
            != Some(OsStr::new("louiselm-launch"))
    {
        return Err("running launcher release is untrusted");
    }

    let paths = LauncherPaths::system();
    let authority_deadline = std::time::Instant::now()
        .checked_add(BROKER_TIMEOUT)
        .unwrap_or_else(std::time::Instant::now);
    let config = runtime_config_with_deadline(&paths, authority_deadline)
        .map_err(|_| "launcher authority is invalid")?;
    if running.release_id.as_deref() != Some(config.release_id.as_str()) {
        return Err("running launcher release does not match installed authority");
    }
    if operator_required {
        let sudo_uid =
            canonical_sudo_uid().ok_or("launcher invocation is not the installed operator")?;
        if sudo_uid != config.operator_uid {
            return Err("launcher invocation is not the installed operator");
        }
    }
    Ok((paths, config))
}

fn certification(worker: bool) -> Result<i32, &'static str> {
    use louiselm_skills::conformance::{ReportResult, installed};
    use std::io::{Read, Write};
    let (paths, config) = authority(!worker)?;
    let deadline = std::time::Instant::now() + Duration::from_mins(3);
    let certificate = if worker {
        let mut input = String::new();
        io::stdin().take(32).read_to_string(&mut input).map_err(|_| "certifier owner unavailable")?;
        let parent: u32 = input.parse().map_err(|_| "certifier owner invalid")?;
        if input != parent.to_string() { return Err("certifier owner invalid"); }
        installed::certify(&paths, deadline, parent)
    } else {
        installed::certify_isolated(&paths, &config, deadline)
    }.map_err(|_| "certification unavailable; inspect protected conformance state and required host profile")?;
    let bytes = certificate
        .canonical_bytes()
        .map_err(|_| "invalid certification evidence")?;
    io::stdout()
        .lock()
        .write_all(&bytes)
        .map_err(|_| "certification output unavailable")?;
    Ok(i32::from(
        certificate.observations.result() != Ok(ReportResult::Passed),
    ))
}

fn run() -> Result<i32, &'static str> {
    let (paths, config) = authority(true)?;

    let input = io::stdin()
        .as_fd()
        .try_clone_to_owned()
        .map_err(|_| "controller stdin unavailable")?;
    let output = io::stdout()
        .as_fd()
        .try_clone_to_owned()
        .map_err(|_| "controller stdout unavailable")?;
    let mut input = BufReader::new(File::from(input));
    let request = read_launch_frame(&mut input).map_err(|_| "launch document rejected")?;
    let registry = Arc::new(
        Registry::open_trusted(Path::new(SYSTEM_REGISTRY_ROOT))
            .map_err(|_| "launch registry is untrusted")?,
    );
    let signer = Arc::new(
        InstalledLaunchSigner::open(&paths, BROKER_TIMEOUT)
            .map_err(|_| "launcher signing authority rejected")?,
    );
    if signer.release_id() != config.release_id {
        return Err("launcher signing release does not match installed authority");
    }
    let platform = Arc::new(
        SystemLaunchPlatform::new(paths, config.clone(), BROKER_TIMEOUT)
            .map_err(|_| "launcher platform authority rejected")?,
    );
    let broker = connect_control_broker(&config, BROKER_TIMEOUT)
        .map_err(|_| "Control broker unavailable")?;
    let supervisor = LaunchSupervisor::new_with_authorization_timeout(
        broker,
        signer,
        platform,
        registry,
        Path::new(SYSTEM_SESSIONS_ROOT).to_owned(),
        BROKER_TRANSACTION_TIMEOUT,
        BROKER_AUTHORIZATION_TIMEOUT,
    );
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| "system clock unavailable")?
        .as_millis()
        .try_into()
        .map_err(|_| "system clock unavailable")?;
    let (sender, receiver) = mpsc::sync_channel(1);
    let launch = request.digest();
    let run_id = request.run_id.clone();
    let session_id = request.session_id.clone();
    supervisor
        .launch(
            request,
            config.operator_uid,
            now_ms,
            Box::new(move |result| {
                let _ = sender.try_send(result);
            }),
        )
        .map_err(|_| "launch supervisor unavailable")?;
    let session = receiver
        .recv()
        .map_err(|_| "launch supervisor exited; inspect this Session's terminal evidence; missing proof requires administrative reboot recovery")?
        .map_err(|error| {
            eprintln!(
                "LOUISELM_LAUNCH_FAILURE {}",
                failure_diagnostic(&error, &run_id, &session_id)
            );
            // SupervisorError Display is deliberately payload-free; preserve its
            // actionable category instead of hiding every failed launch alike.
            eprintln!("louiselm-launch: {error}");
            "authorized launch failed"
        })?;
    let exit = session
        .relay_stdio(
            RelayStdio::new(input, File::from(output))
                .map_err(|_| "controller stdio unavailable")?,
        )
        .map_err(|_| "Agent relay failed")?;
    // The relay discards Agent stderr. Only this installed launcher reports
    // settlement on its private diagnostic pipe, never on the ACP stream.
    if let Some(disposal) = exit.disposal {
        use std::io::Write;
        writeln!(
            io::stderr().lock(),
            "LOUISELM_DISPOSAL/1 {} {}",
            launch.hex(),
            disposal.hex()
        )
        .map_err(|_| "Disposal acknowledgement output unavailable")?;
    }
    Ok(exit.code)
}

fn failure_diagnostic(
    error: &SupervisorError,
    run_id: &str,
    session_id: &str,
) -> serde_json::Value {
    let (phase, code) = error.diagnostic_parts();
    let next_step = match error {
        SupervisorError::RecoveryRequired { .. } | SupervisorError::CleanupUnproven => {
            "recovery_required"
        }
        SupervisorError::StartupDeliveryPending { .. } => "delivery_pending",
        SupervisorError::StartupKeyCleanupPending { .. } => "key_cleanup_pending",
        _ => "inspect",
    };
    serde_json::json!({
        "schema": "louiselm.launch-failure/2",
        "run_id": run_id,
        "session_id": session_id,
        "phase": phase,
        "code": code,
        "next_step": next_step,
    })
}

fn preparation() -> Result<i32, &'static str> {
    use std::io::Write;
    let (paths, config) = authority(true)?;
    let request =
        read_launch_frame(&mut io::stdin().lock()).map_err(|_| "launch document rejected")?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|time| u64::try_from(time.as_millis()).ok())
        .ok_or("system clock unavailable")?;
    let prepared = louiselm_skills::conformance::preparation::prepare(
        &paths,
        &config,
        &request,
        now,
        std::time::Instant::now() + BROKER_TIMEOUT,
    )
    .map_err(
        |_| "conformance preparation refused; restore host evidence or inspect launcher policy",
    )?;
    let bytes = serde_json::to_vec(&prepared).map_err(|_| "preparation unavailable")?;
    io::stdout()
        .lock()
        .write_all(&bytes)
        .map_err(|_| "preparation output unavailable")?;
    Ok(0)
}

fn canonical_sudo_uid() -> Option<u32> {
    let raw = std::env::var("SUDO_UID").ok()?;
    let parsed = raw.parse::<u32>().ok()?;
    (parsed != 0 && parsed.to_string() == raw).then_some(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failure_diagnostic_preserves_cause_and_cleanup_action() {
        let cause = SupervisorError::PreparationFailed {
            phase: "workspace_prepare",
            code: "unavailable",
        };
        let cases = [
            (cause.clone(), "workspace_prepare", "unavailable", "inspect"),
            (
                SupervisorError::RecoveryRequired {
                    failure: Box::new(cause.clone()),
                },
                "workspace_prepare",
                "unavailable",
                "recovery_required",
            ),
            (
                SupervisorError::StartupDeliveryPending {
                    failure: Box::new(cause.clone()),
                },
                "workspace_prepare",
                "unavailable",
                "delivery_pending",
            ),
            (
                SupervisorError::StartupKeyCleanupPending {
                    failure: Box::new(cause),
                },
                "workspace_prepare",
                "unavailable",
                "key_cleanup_pending",
            ),
            (
                SupervisorError::CleanupUnproven,
                "launcher",
                "cleanup_unproven",
                "recovery_required",
            ),
        ];
        for (error, phase, code, next_step) in cases {
            assert_eq!(
                failure_diagnostic(&error, "run-1", "worker-1"),
                serde_json::json!({
                    "schema": "louiselm.launch-failure/2",
                    "run_id": "run-1",
                    "session_id": "worker-1",
                    "phase": phase,
                    "code": code,
                    "next_step": next_step,
                })
            );
        }
    }

    #[test]
    fn session_lifecycle_keeps_original_deadline() {
        assert_eq!(BROKER_TRANSACTION_TIMEOUT, Duration::from_secs(30));
        assert_eq!(BROKER_AUTHORIZATION_TIMEOUT, Duration::from_secs(40));
    }

    #[test]
    fn failed_delivery_subject_is_one_bounded_identifier_without_paths_or_trailing_input() {
        assert_eq!(failed_launch_subject(b"session\n"), Ok("session"));
        let invalid: &[&[u8]] = &[
            b"",
            b"session",
            b"../other\n",
            b"session\nother\n",
            b"session\0\n",
            b"\xff\n",
        ];
        for bytes in invalid {
            assert_eq!(
                failed_launch_subject(bytes),
                Err("one bounded original Session id line is required")
            );
        }
        let mut oversized = vec![b'a'; 129];
        oversized.push(b'\n');
        assert_eq!(
            failed_launch_subject(&oversized),
            Err("one bounded original Session id line is required")
        );
    }
}
