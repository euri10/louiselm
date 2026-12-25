//! Durable, local-first capture records and filesystem storage.

mod attention;
mod attention_socket;
pub mod cli;
pub mod compatibility;
mod fcm;
mod hex;
mod identity;
mod model;
mod network;
mod openai;
mod operator_socket;
mod pairing;
mod permissions;
mod phone_control;
mod phone_lock;
mod phone_projects;
mod receiver;
#[cfg(test)]
#[path = "../tests/support/socket_fixture.rs"]
mod socket_fixture;
mod store;
mod time;
mod transcription;
mod voice;

pub use attention::{
    AttentionDraft, AttentionError, AttentionItem, AttentionKey, AttentionKind,
    AttentionPhoneControl, AttentionSnapshot, AttentionStore, AttentionSubjectKind,
    AttentionSummary,
};
pub use attention_socket::{AttentionSocket, AttentionSocketError, AttentionSocketMessage};
pub use identity::{IdentityError, TlsIdentity};
pub use model::{
    CaptureDraft, CaptureRecord, CaptureSource, CaptureState, Transcript, TranscriptionState,
};
pub use network::{NetworkProfile, NetworkProfileError, NetworkProfileKind};
pub use openai::OpenAiTranscriber;
pub use pairing::{
    DeviceCredential, DeviceStatus, NotificationFailure, NotificationHealth, NotificationStatus,
    NotificationTargetStatus, PairingError, PairingOffer, PairingRegistry, PairingStatus,
};
pub use phone_control::{
    ActionEvidence, ActionEvidenceError, ActionEvidenceKind, ActionEvidenceStore, ActionIdentity,
    ActionOutcome, ActionReservation, PhoneControlError, ReplacementLink,
    run_managed_registration_writer, verify_phone_control_frame,
};
pub use phone_projects::{
    PhoneProjectError, PhoneProjectIdentity, PhoneProjectPage, PhoneProjectRoot,
    PhoneProjectRootPage, PhoneProjectStore,
};
pub use receiver::Receiver;
pub use store::{Capture, IngestOutcome, MAX_CAPTURE_BYTES, Store, StoreError};
pub use transcription::{
    Transcriber, TranscriptRequest, TranscriptionError, TranscriptionErrorKind, TranscriptionWorker,
};
pub use voice::{VoiceArchive, VoiceAssociation, VoiceJob, VoiceStatus, VoiceTranscriptionWorker};
