//! Keep a connection's diagnostic with its worker until a later accept reaps it.

use louiselm_skills::broker::{BrokerError, BrokerSession, service::WorkerError};
use std::thread::JoinHandle;

pub(super) type Worker = JoinHandle<Result<(), WorkerError>>;

pub(super) fn run(
    handshake: Result<BrokerSession, WorkerError>,
    serve: impl FnOnce(&mut BrokerSession) -> Result<(), BrokerError>,
) -> Result<(), WorkerError> {
    let mut session = handshake?;
    serve(&mut session).map_err(|error| session.worker_error(error))
}

pub(super) fn join(worker: Worker) -> Option<String> {
    match worker.join() {
        Ok(Ok(())) => None,
        Ok(Err(error)) => Some(format!("louiselm-control: Session worker: {error}")),
        Err(_) => Some("louiselm-control: Session worker failed".into()),
    }
}
