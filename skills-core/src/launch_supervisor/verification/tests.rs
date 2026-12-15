//! Completion ordering and sticky cleanup failure at the worker boundary.
#![allow(
    clippy::unwrap_used,
    clippy::panic,
    reason = "Fixtures force worker ordering and assert cleanup and panic propagation."
)]

use super::*;
use crate::launch_supervisor::verification_inputs::check_toolchain;
use std::{os::unix::fs::symlink, process::Command, sync::mpsc};

#[test]
fn toolchain_check_refuses_missing_or_drifted_installation() {
    let root = tempfile::tempdir().unwrap();
    let program = root.path().join("verifier-toolchain");
    assert_eq!(
        check_toolchain(&program),
        Err(SupervisorError::VerifierToolchainUnavailable)
    );

    // A sibling spawn can retain a script writer until exec (ETXTBSY).
    // Replace the path with links to executables we never open for writing.
    let install = |target: &str| {
        let next = root.path().join("next");
        symlink(target, &next).unwrap();
        fs::rename(next, &program).unwrap();
    };

    // Model the inherited descriptor surviving the original writer.
    let writer = File::create(&program).unwrap();
    let inherited = writer.try_clone().unwrap();
    drop(writer);
    install("/bin/true");
    assert_eq!(check_toolchain(&program), Ok(()));
    drop(inherited);

    install("/bin/false");
    let status = Command::new(&program).arg("check").status().unwrap();
    assert_eq!(status.code(), Some(1));
    assert_eq!(
        check_toolchain(&program),
        Err(SupervisorError::VerifierToolchainUnavailable)
    );
}

#[test]
fn completion_releases_busy_state_before_callback_returns() {
    completion_ordering(false);
}

#[test]
fn failed_cleanup_is_visible_before_completion_and_stays_sticky() {
    completion_ordering(true);
}

fn completion_ordering(failed_cleanup: bool) {
    let (release_operation, operation_gate) = mpsc::channel();
    let (sender, receiver) = mpsc::channel();
    let (release_callback, callback_gate) = mpsc::channel();
    let cleanup_failed = Arc::new(AtomicBool::new(false));
    let cleanup_flag = Arc::clone(&cleanup_failed);
    let completed = Arc::new(AtomicBool::new(false));
    let completion_flag = Arc::clone(&completed);
    let error = if failed_cleanup {
        SupervisorError::CleanupUnproven
    } else {
        SupervisorError::AuthorizationRejected
    };
    let expected_error = error.clone();
    let mut worker = Worker {
        cancelled: Arc::new(AtomicBool::new(false)),
        completed,
        start_gate: Arc::new(Mutex::new(())),
        cleanup_failed,
        thread: Some(thread::spawn(move || {
            operation_gate.recv_timeout(Duration::from_secs(5)).unwrap();
            finish(
                Err(error),
                &cleanup_flag,
                &completion_flag,
                Box::new(move |result| {
                    sender.send(result).unwrap();
                    // Force the scheduling window: the consumer sees completion
                    // while this thread remains inside the callback.
                    callback_gate.recv_timeout(Duration::from_secs(5)).unwrap();
                }),
            )
        })),
    };
    assert!(
        !worker.finished(),
        "active verification must remain exclusive"
    );
    release_operation.send(()).unwrap();
    let result = receiver.recv_timeout(Duration::from_secs(5)).unwrap();
    let ready = worker.finished();
    let cleanup_visible = worker.cleanup_failed.load(Ordering::Acquire);
    let thread_finished = worker.thread.as_ref().unwrap().is_finished();
    release_callback.send(()).unwrap();
    let expected_cleanup = if failed_cleanup {
        Err(SupervisorError::CleanupUnproven)
    } else {
        Ok(())
    };
    assert_eq!(worker.cancel(), expected_cleanup);
    assert_eq!(worker.cancel(), expected_cleanup);
    assert_eq!(result, Err(expected_error));
    assert_eq!(cleanup_visible, failed_cleanup);
    assert!(!thread_finished, "callback gate must hold the worker alive");
    assert!(
        ready,
        "a delivered result must not leave verification falsely busy"
    );
}

#[test]
fn repeated_cancellation_cannot_forget_unproven_cleanup() {
    let mut worker = Worker {
        cancelled: Arc::new(AtomicBool::new(false)),
        completed: Arc::new(AtomicBool::new(false)),
        start_gate: Arc::new(Mutex::new(())),
        cleanup_failed: Arc::new(AtomicBool::new(false)),
        thread: Some(thread::spawn(|| Err(SupervisorError::CleanupUnproven))),
    };
    assert_eq!(worker.cancel(), Err(SupervisorError::CleanupUnproven));
    assert_eq!(worker.cancel(), Err(SupervisorError::CleanupUnproven));
}

#[test]
fn callback_panic_preserves_cleanup_failure_after_completion() {
    let cleanup_failed = Arc::new(AtomicBool::new(false));
    let cleanup_flag = Arc::clone(&cleanup_failed);
    let completed = Arc::new(AtomicBool::new(false));
    let completion_flag = Arc::clone(&completed);
    let mut worker = Worker {
        cancelled: Arc::new(AtomicBool::new(false)),
        completed,
        start_gate: Arc::new(Mutex::new(())),
        cleanup_failed,
        thread: Some(thread::spawn(move || {
            finish(
                Err(SupervisorError::AuthorizationRejected),
                &cleanup_flag,
                &completion_flag,
                Box::new(|_| panic!("callback failed")),
            )
        })),
    };
    assert_eq!(worker.cancel(), Err(SupervisorError::CleanupUnproven));
    assert!(worker.finished());
    assert_eq!(worker.cancel(), Err(SupervisorError::CleanupUnproven));
}
