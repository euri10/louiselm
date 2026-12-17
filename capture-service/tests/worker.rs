//! Behavioral coverage for worker.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Test fixtures abort on setup failure and assert failures directly."
)]

use std::{collections::VecDeque, io::Cursor, sync::Mutex};

use louiselm_capture::{
    CaptureDraft, CaptureSource, IngestOutcome, Store, StoreError, Transcriber, TranscriptRequest,
    TranscriptionError, TranscriptionWorker,
};

struct FakeTranscriber {
    responses: Mutex<VecDeque<Result<String, TranscriptionError>>>,
}

impl Transcriber for FakeTranscriber {
    fn name(&self) -> &'static str {
        "fake"
    }

    fn model(&self) -> &'static str {
        "accurate"
    }

    fn transcribe(&self, request: TranscriptRequest<'_>) -> Result<String, TranscriptionError> {
        assert!(request.audio_path.is_file());
        self.responses
            .lock()
            .expect("responses")
            .pop_front()
            .expect("configured response")
    }
}

fn ingest(store: &Store, id: &str) {
    store
        .ingest(
            &CaptureDraft {
                id: id.to_owned(),
                source: CaptureSource::Android,
                recorded_at_ms: 1_765_000_000_000,
                duration_ms: 1_000,
                mime_type: "audio/mp4".to_owned(),
            },
            Cursor::new(b"speech"),
        )
        .expect("ingest");
}

#[test]
fn worker_retries_transient_failures_after_backoff_and_completes_once() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = Store::new(temporary.path()).expect("store");
    let id = uuid::Uuid::new_v4().to_string();
    ingest(&store, &id);
    let provider = FakeTranscriber {
        responses: Mutex::new(VecDeque::from([
            Err(TranscriptionError::transient("service unavailable")),
            Ok("captured idea".to_owned()),
        ])),
    };
    let worker = TranscriptionWorker::new(&store, &provider);

    assert_eq!(worker.process_ready(1_000).expect("first pass"), 1);
    let retrying = store.capture(&id).expect("retrying");
    assert_eq!(retrying.state.transcription.status, "retrying");
    assert_eq!(retrying.state.transcription.attempts, 1);
    assert_eq!(
        retrying.state.transcription.last_error.as_deref(),
        Some("service unavailable")
    );
    assert_eq!(worker.process_ready(5_999).expect("too early"), 0);
    assert_eq!(worker.process_ready(6_000).expect("second pass"), 1);
    assert_eq!(
        store
            .capture(&id)
            .expect("completed")
            .state
            .transcription
            .status,
        "completed"
    );
    assert_eq!(
        store.transcript(&id).expect("transcript").text,
        "captured idea"
    );
    assert_eq!(worker.process_ready(7_000).expect("already complete"), 0);
}

#[test]
fn permanent_failure_waits_for_explicit_retry() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = Store::new(temporary.path()).expect("store");
    let id = uuid::Uuid::new_v4().to_string();
    ingest(&store, &id);
    let provider = FakeTranscriber {
        responses: Mutex::new(VecDeque::from([
            Err(TranscriptionError::permanent("authentication failed")),
            Ok("after repair".to_owned()),
        ])),
    };
    let worker = TranscriptionWorker::new(&store, &provider);

    assert_eq!(worker.process_ready(1_000).expect("failure"), 1);
    assert_eq!(
        store
            .capture(&id)
            .expect("failed")
            .state
            .transcription
            .status,
        "failed"
    );
    assert_eq!(worker.process_ready(99_000).expect("paused"), 0);
    store.retry_transcription(&id).expect("explicit retry");
    assert_eq!(worker.process_ready(99_000).expect("repaired"), 1);
    assert_eq!(
        store.transcript(&id).expect("transcript").text,
        "after repair"
    );
}

#[derive(Default)]
struct CountingProvider {
    calls: Mutex<Vec<String>>,
    interrupt: bool,
}

impl Transcriber for CountingProvider {
    fn name(&self) -> &'static str {
        "local"
    }
    fn model(&self) -> &'static str {
        "test"
    }
    fn transcribe(&self, request: TranscriptRequest<'_>) -> Result<String, TranscriptionError> {
        let id = request.audio_path.parent().unwrap().file_name().unwrap();
        self.calls
            .lock()
            .unwrap()
            .push(id.to_str().unwrap().to_owned());
        assert!(!self.interrupt, "interrupted after submitting");
        Ok("one\n\ntwo".into())
    }
}

const FIRST: &str = "11111111-1111-4111-8111-111111111111";
const SECOND: &str = "22222222-2222-4222-8222-222222222222";

#[test]
fn empty_local_audio_never_reaches_the_provider_or_reserves_the_id() {
    let root = tempfile::tempdir().unwrap();
    let store = Store::new(root.path()).unwrap();
    let draft = CaptureDraft {
        id: FIRST.into(),
        source: CaptureSource::Neovim,
        recorded_at_ms: 1000,
        duration_ms: 120,
        mime_type: "audio/wav".into(),
    };
    let result = store.ingest(&draft, std::io::empty());
    let provider = CountingProvider::default();
    let worker = TranscriptionWorker::new(&store, &provider);
    let processed = worker.process_ready(2000).unwrap();
    assert_eq!(provider.calls.lock().unwrap().len(), 0);
    assert_eq!(processed, 0);
    assert!(
        matches!(result, Err(StoreError::InvalidCapture(message)) if message.contains("empty"))
    );
    assert_eq!(root.path().read_dir().unwrap().count(), 0);

    for expected in [IngestOutcome::Created, IngestOutcome::Existing] {
        assert_eq!(store.ingest(&draft, &b"speech"[..]).unwrap(), expected);
    }
    assert_eq!(store.list().unwrap().len(), 1);
    assert_eq!(worker.process_ready(3000).unwrap(), 1);
    assert_eq!(*provider.calls.lock().unwrap(), [FIRST]);
}

#[test]
fn damaged_results_never_submit_or_block_later_recordings() {
    for damage in ["torn", "unreadable", "wrong capture", "dangling link"] {
        let root = tempfile::tempdir().unwrap();
        let store = Store::new(root.path()).unwrap();
        ingest(&store, FIRST);
        let path = root.path().join(FIRST).join("transcript.json");
        match damage {
            "torn" => std::fs::write(&path, "{").unwrap(),
            "unreadable" => std::fs::create_dir(&path).unwrap(),
            "dangling link" => std::os::unix::fs::symlink("missing", &path).unwrap(),
            _ => std::fs::write(
                &path,
                serde_json::json!({
                    "capture_id": SECOND, "schema_version": 1, "provider":"local",
                    "model":"test", "created_at_ms": 1000, "text":"private"
                })
                .to_string(),
            )
            .unwrap(),
        }
        let provider = CountingProvider::default();
        let pass = TranscriptionWorker::new(&store, &provider).process_ready(1000);
        assert_eq!(provider.calls.lock().unwrap().len(), 0, "{damage}");
        pass.unwrap();
        let job = store.capture(FIRST).unwrap().state.transcription;
        assert_eq!(job.status, "failed");
        assert_eq!(job.attempts, 0);
        let message = match damage {
            "unreadable" | "dangling link" => "transcript is unreadable",
            _ => "transcript is invalid",
        };
        assert_eq!(job.last_error.as_deref(), Some(message));
        ingest(&store, SECOND);
        let reopened = Store::new(root.path()).unwrap();
        TranscriptionWorker::new(&reopened, &provider)
            .process_ready(2000)
            .unwrap();
        assert_eq!(*provider.calls.lock().unwrap(), [SECOND]);
        assert_eq!(reopened.transcript(SECOND).unwrap().text, "one\n\ntwo");
        if damage == "torn" {
            assert_eq!(std::fs::read(&path).unwrap(), b"{");
        }
    }
}

#[test]
fn interrupted_submission_cannot_automatically_replay() {
    let root = tempfile::tempdir().unwrap();
    let store = Store::new(root.path()).unwrap();
    ingest(&store, FIRST);
    let interrupted = CountingProvider {
        interrupt: true,
        ..Default::default()
    };
    assert!(
        std::panic::catch_unwind(
            || TranscriptionWorker::new(&store, &interrupted).process_ready(1000)
        )
        .is_err()
    );
    assert_eq!(*interrupted.calls.lock().unwrap(), [FIRST]);
    let reopened = Store::new(root.path()).unwrap();
    let provider = CountingProvider::default();
    TranscriptionWorker::new(&reopened, &provider)
        .process_ready(2000)
        .unwrap();
    assert_eq!(provider.calls.lock().unwrap().len(), 0);
    assert_eq!(
        reopened.capture(FIRST).unwrap().state.transcription.status,
        "failed"
    );
}

#[test]
fn published_result_recovers_before_state_acknowledgement() {
    let root = tempfile::tempdir().unwrap();
    let store = Store::new(root.path()).unwrap();
    ingest(&store, FIRST);
    let path = root.path().join(FIRST).join("state.json");
    let mut unacknowledged = store.capture(FIRST).unwrap().state;
    unacknowledged.transcription.status = "submitting".into();
    unacknowledged.transcription.attempts = 1;
    let provider = CountingProvider::default();
    TranscriptionWorker::new(&store, &provider)
        .process_ready(1000)
        .unwrap();
    std::fs::write(path, serde_json::to_vec(&unacknowledged).unwrap()).unwrap();
    let reopened = Store::new(root.path()).unwrap();
    TranscriptionWorker::new(&reopened, &provider)
        .process_ready(2000)
        .unwrap();
    assert_eq!(*provider.calls.lock().unwrap(), [FIRST]);
    assert_eq!(
        reopened.capture(FIRST).unwrap().state.transcription.status,
        "completed"
    );
}

#[test]
fn missing_completed_result_and_unreadable_state_do_not_block_new_audio() {
    let root = tempfile::tempdir().unwrap();
    let store = Store::new(root.path()).unwrap();
    ingest(&store, FIRST);
    let provider = CountingProvider::default();
    let worker = TranscriptionWorker::new(&store, &provider);
    worker.process_ready(1000).unwrap();
    std::fs::remove_file(root.path().join(FIRST).join("transcript.json")).unwrap();
    assert!(
        matches!(store.retry_transcription(FIRST), Err(louiselm_capture::StoreError::InvalidCapture(message)) if message == "completed transcript is missing")
    );
    worker.process_ready(2000).unwrap();
    std::fs::write(root.path().join(FIRST).join("state.json"), "{").unwrap();
    ingest(&store, SECOND);
    worker.process_ready(3000).unwrap();
    assert_eq!(*provider.calls.lock().unwrap(), [FIRST, SECOND]);
}
