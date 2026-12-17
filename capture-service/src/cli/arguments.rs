//! Closed capture command grammar; parsing has no storage or service effects.

use clap::{Args, Parser, Subcommand};
use std::{net::SocketAddr, path::PathBuf};

#[derive(Parser)]
#[command(name = "louiselm-capture", version, about, after_help = transcription_help())]
pub(super) struct Cli {
    #[arg(long)]
    pub require_interface: Option<u32>,
    #[command(subcommand)]
    pub command: Option<Command>,
}

#[derive(Subcommand)]
pub(super) enum Command {
    /// Print release and interface metadata as JSON.
    Metadata,
    /// Ingest a local audio file into the durable inbox.
    IngestLocal {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        id: Option<String>,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        recorded_at_ms: u64,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        duration_ms: u64,
        #[arg(long)]
        mime: String,
    },
    /// List captures as JSON.
    List,
    /// Report capture and delivery status as JSON.
    Status,
    /// List existing paired devices through the local managed service.
    PairingStatus,
    #[command(hide = true)]
    ManagedPairingStatus,
    /// Inspect durable Attention.
    Attention {
        #[command(subcommand)]
        command: Attention,
    },
    /// Verify phone-control authentication for a local controller.
    PhoneControl {
        #[command(subcommand)]
        command: PhoneControl,
    },
    /// Retry a capture's transcription.
    Retry { id: String },
    /// Process currently ready transcriptions once.
    #[command(after_help = transcription_help())]
    TranscribeOnce,
    /// Manage durable Runs and generated-work reservations.
    Run {
        #[command(subcommand)]
        command: Run,
    },
    /// Configure one private receiver network profile.
    ConfigureNetwork {
        #[arg(long, value_parser = ["lan", "overlay", "private"])]
        profile: String,
        #[arg(long)]
        bind: SocketAddr,
        #[arg(long)]
        url: String,
    },
    /// Pair a phone, optionally writing a new private SVG file.
    Pair {
        #[arg(long)]
        svg: Option<PathBuf>,
    },
    /// Revoke a paired device.
    RevokeDevice { id: String },
    /// Retry failed notification deliveries.
    RetryNotifications,
    /// Start the configured capture service.
    #[command(after_help = transcription_help())]
    Serve,
}

#[derive(Subcommand)]
pub(super) enum PhoneControl {
    /// Verify the inherited native boot-clock descriptor.
    #[command(hide = true)]
    VerifyClock,
    /// Verify the inherited native receiver-process descriptor.
    #[command(hide = true)]
    VerifyProcess {
        #[arg(long, value_parser = clap::value_parser!(u32).range(1..=2147483647))]
        pid: u32,
        #[arg(long, value_parser = clap::value_parser!(u32).range(1..=2147483647))]
        editor_pid: u32,
        #[arg(long)]
        namespace: String,
    },
    /// Read and authenticate one controller frame from standard input.
    Verify,
    /// Persist an exact native-owner action reservation or outcome.
    OwnerJournal,
    /// Obtain a revocation-fenced permit for one previously admitted queue entry.
    #[command(hide = true)]
    DispatchQueued {
        #[arg(long)]
        controller_id: String,
        #[arg(long)]
        subject_id: String,
        #[arg(long)]
        entry_id: String,
        #[arg(long)]
        grant_id: String,
        #[arg(long)]
        grant_revision: u64,
        #[arg(long)]
        receiver_identity: String,
        #[arg(long)]
        project: String,
        #[arg(long)]
        agent: String,
    },
    /// Remove archived details of one positively completed ordinary phone Send.
    RemoveActionDetails {
        #[arg(long)]
        operation_id: String,
    },
    /// Make one exact, reviewed private selection available for phone reads.
    PublishPrepared {
        #[arg(long)]
        run_id: String,
        #[arg(long)]
        source_id: String,
        #[arg(long)]
        checkout_id: String,
        #[arg(long)]
        selection: String,
        #[arg(long, requires = "expected_revision")]
        registration_id: Option<String>,
        #[arg(long, requires = "registration_id", value_parser = clap::value_parser!(u64).range(1..))]
        expected_revision: Option<u64>,
    },
    /// List owner-local, explicitly published prepared Run identities.
    ListPrepared,
    /// Inspect one retained private selection revision locally.
    InspectPrepared {
        #[arg(long)]
        registration_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        revision: u64,
    },
    /// Open the current published private selection for a waiting controller, without starting it.
    OpenPrepared {
        #[arg(long)]
        registration_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        revision: u64,
    },
    /// Record an exact owner's reviewed binding; this does not authorize or start execution.
    AdmitPrepared {
        #[arg(long)]
        registration_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        revision: u64,
        #[arg(long)]
        selection_sha256: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        generated_work_max: u64,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        park_ttl_ms: u64,
    },
    /// Remove one exact revision from phone discovery without deleting it.
    UnpublishPrepared {
        #[arg(long)]
        registration_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        expected_revision: u64,
    },
    /// Freeze a selected original project for a future phone-bound Run.
    FreezeRunSource {
        #[arg(long)]
        project_id: String,
        #[arg(long)]
        run_id: String,
        #[arg(long)]
        snapshot: String,
        #[arg(long = "include")]
        includes: Vec<String>,
    },
    /// Inspect an exact previously recorded source freeze.
    InspectRunSource {
        #[arg(long)]
        run_id: String,
    },
    /// Materialize a separate, still-unreviewed checkout from the exact freeze.
    PrepareRunCheckout {
        #[arg(long)]
        run_id: String,
        #[arg(long)]
        source_id: String,
        #[arg(long)]
        checkout: String,
    },
    /// Inspect the retained checkout creation proof.
    InspectRunCheckout {
        #[arg(long)]
        run_id: String,
    },
    /// List retained private root identities for desktop approval.
    ProjectRoots {
        #[arg(long, default_value = "")]
        after: String,
    },
    /// List retained private projects for desktop review.
    Projects {
        #[arg(long, default_value = "")]
        after: String,
    },
    /// Record a selected project and its verified parent roots.
    RegisterProject {
        #[arg(long)]
        path: String,
        #[arg(long = "root-id", required = true)]
        root_ids: Vec<String>,
    },
    /// Explicitly relate additional selected roots to an existing project.
    LinkProjectRoots {
        #[arg(long)]
        project_id: String,
        #[arg(long = "root-id", required = true)]
        root_ids: Vec<String>,
    },
    /// Record a locally selected root without granting a phone access.
    RegisterRoot {
        #[arg(long)]
        path: String,
    },
    /// Inspect a phone grant and whether its scope needs re-approval.
    InspectGrant {
        #[arg(long)]
        device_id: String,
    },
    /// Re-approve the complete scope of a legacy phone grant.
    ApproveLegacyScope {
        #[arg(long)]
        device_id: String,
        #[arg(long)]
        grant_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        grant_revision: u64,
        #[arg(long)]
        scope_digest: String,
        #[arg(long)]
        enrolled_key: String,
        #[arg(long = "project")]
        projects: Vec<String>,
        #[arg(long = "agent")]
        agents: Vec<String>,
        #[arg(long = "group", value_parser = ["read", "operate_sessions", "control_runs", "saved_results"])]
        groups: Vec<String>,
        /// Confirm the supplied lists are the complete intended scope, including empty lists.
        #[arg(long, required = true)]
        confirm_complete_scope: bool,
    },
    /// Confirm one project for a reviewed legacy path-only grant.
    ConfirmLegacyProject {
        #[arg(long)]
        device_id: String,
        #[arg(long)]
        grant_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        grant_revision: u64,
        #[arg(long)]
        scope_digest: String,
        #[arg(long)]
        project_id: String,
    },
    /// Replace damaged legacy confirmations with one explicitly selected project.
    RecoverLegacyProject {
        #[arg(long)]
        device_id: String,
        #[arg(long)]
        grant_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        grant_revision: u64,
        #[arg(long)]
        scope_digest: String,
        #[arg(long)]
        project_id: String,
        /// Acknowledge that all damaged confirmations will be discarded.
        #[arg(long, required = true)]
        discard_damaged_confirmations: bool,
    },
    /// Start an enrollment for an already paired device.
    Start {
        #[arg(long)]
        device_id: String,
    },
    /// Inspect the current matching code and submitted phone keys.
    Inspect {
        #[arg(long)]
        device_id: String,
    },
    /// Cancel an exact pending enrollment.
    Cancel {
        #[arg(long)]
        device_id: String,
        #[arg(long)]
        enrollment_id: String,
    },
    /// Approve both exact submitted keys and local workspace scope.
    Approve {
        #[arg(long)]
        device_id: String,
        #[arg(long)]
        enrollment_id: String,
        /// Act key from the same pending enrollment.
        #[arg(long)]
        enrolled_key: String,
        /// Unlocked-device read key from the same pending enrollment.
        #[arg(long)]
        read_key: String,
        #[arg(long = "project")]
        projects: Vec<String>,
        /// Reuse the exact root identities in the same order as --project.
        #[arg(long = "project-root-id")]
        project_root_ids: Vec<String>,
        #[arg(long = "agent")]
        agents: Vec<String>,
        #[arg(long = "group", value_parser = ["read", "operate_sessions", "control_runs", "saved_results"])]
        groups: Vec<String>,
    },
    /// Disable workspace access while retaining capture pairing.
    Disable {
        #[arg(long)]
        device_id: String,
    },
    /// Revoke both workspace access and capture pairing.
    Forget {
        #[arg(long)]
        device_id: String,
    },
}

fn transcription_help() -> String {
    format!(
        "Transcription configuration:\n  LOUISELM_CAPTURE_OPENAI_API_KEY supplies the capture credential.\n  LOUISELM_TRANSCRIPTION_MODEL (default: {}) overrides the file-transcription Model.\n  serve also requires LOUISELM_TRANSCRIPTION_ENABLED=true.",
        super::DEFAULT_MODEL
    )
}

#[derive(Clone, Copy, Subcommand)]
pub(super) enum Attention {
    /// List unresolved items.
    List,
    /// Summarize unresolved items.
    Status,
}

#[derive(Args)]
pub(super) struct SessionArgs {
    #[arg(long)]
    pub id: String,
    #[arg(long)]
    pub session_id: String,
    #[arg(long)]
    pub agent: String,
    #[arg(long)]
    pub acp_session_id: String,
    #[arg(long)]
    pub cwd: String,
    #[arg(long, action = clap::ArgAction::Set)]
    pub load_session: bool,
}

#[derive(Subcommand)]
pub(super) enum Run {
    /// Admit a Run with an explicit generated-work ceiling.
    Admit {
        #[arg(long)]
        id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        generated_work_max: u64,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        park_ttl_ms: u64,
    },
    /// Attach a Session to an active Run.
    Attach(SessionArgs),
    /// Generate Beads work using credentials from the environment.
    Generate {
        #[arg(long)]
        command: String,
        #[arg(last = true, required = true, num_args = 1..)]
        arguments: Vec<String>,
    },
    /// List resumable Runs.
    List,
    /// Persist a cold Park of a Run.
    Park {
        #[command(flatten)]
        session: SessionArgs,
        #[arg(long)]
        claims: String,
        /// JSON object binding each releasable issue ID to its database and `updated_at`.
        #[arg(long, default_value = "{}")]
        claim_guards: String,
    },
    /// Reserve generated-work budget.
    Reserve {
        #[arg(long)]
        mutation_id: String,
        #[arg(long)]
        kind: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        units: u64,
    },
    /// Confirm a generated-work reservation.
    Confirm {
        #[arg(long)]
        mutation_id: String,
        #[arg(long)]
        issue_id: String,
    },
    /// Release a generated-work reservation.
    Release {
        #[arg(long)]
        mutation_id: String,
    },
}
