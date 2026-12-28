use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufReader, BufWriter, Write},
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard, TryLockError},
    thread,
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use thiserror::Error;
use url::Url;
use uuid::Uuid;

use crate::hex::lower_hex;
use crate::permissions::set_private_permissions;
use crate::phone_lock::{FileIdentity, PHONE_LOCKS, PhoneLock};

#[path = "notifications.rs"]
mod notifications;
pub(crate) use notifications::WakeReference;
pub use notifications::{
    NotificationFailure, NotificationHealth, NotificationStatus, NotificationTargetStatus,
};
use notifications::{NotificationRegistration, NotificationState};

const LOCK_TIMEOUT: Duration = Duration::from_secs(2);
const LOCK_RETRY: Duration = Duration::from_millis(10);

/// One-time pairing material intended for a QR payload.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct PairingOffer {
    /// Pairing protocol version.
    #[serde(rename = "v")]
    pub version: u8,
    /// HTTPS receiver URL reachable by the phone.
    #[serde(rename = "u")]
    pub receiver_url: String,
    /// Lowercase SHA-256 fingerprint of the receiver public-key identity.
    #[serde(rename = "i")]
    pub receiver_identity_sha256: String,
    /// Short-lived bearer used only by the pairing endpoint.
    #[serde(rename = "t")]
    pub token: String,
    /// Unix epoch milliseconds after which the token is invalid.
    #[serde(rename = "e")]
    pub expires_at_ms: u64,
}

impl std::fmt::Debug for PairingOffer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PairingOffer(redacted)")
    }
}

/// Secret returned exactly once to a newly paired device.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct DeviceCredential {
    /// Stable public device identifier used for revocation.
    pub device_id: String,
    /// Human-readable device name.
    pub device_name: String,
    /// Bearer credential; only its hash is persisted by the receiver.
    pub credential: String,
}

impl std::fmt::Debug for DeviceCredential {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("DeviceCredential(redacted)")
    }
}

/// Public device information safe to display.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct DeviceStatus {
    /// Stable public device identifier.
    pub device_id: String,
    /// Human-readable name.
    pub device_name: String,
    /// Unix epoch milliseconds when pairing succeeded.
    pub paired_at_ms: u64,
    /// Unix epoch milliseconds of the last durably accepted capture.
    pub last_delivery_at_ms: Option<u64>,
}

/// Public pairing registry state safe to display.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct PairingStatus {
    /// Active devices in stable identifier order.
    pub devices: Vec<DeviceStatus>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct PendingOffer {
    token_sha256: String,
    expires_at_ms: u64,
}

#[derive(Clone, Deserialize, Serialize)]
struct DeviceRecord {
    #[serde(flatten)]
    status: DeviceStatus,
    credential_sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    notification: Option<NotificationRegistration>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(tag = "phase", rename_all = "snake_case", deny_unknown_fields)]
enum PersonalSend {
    Unbound {},
    Eligible {
        receiver: String,
    },
    Starting {
        receiver: String,
        generation: String,
    },
    Ready {
        receiver: String,
        generation: String,
    },
}

#[derive(Clone, Default, Deserialize, Serialize)]
struct RegistryState {
    schema_version: u8,
    pending: Vec<PendingOffer>,
    devices: Vec<DeviceRecord>,
    #[serde(default)]
    notifications: NotificationState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    personal_send: Option<PersonalSend>,
}

impl RegistryState {
    fn revoke(&mut self, device_id: &str) -> Result<(), PairingError> {
        let previous = self.devices.len();
        self.devices
            .retain(|device| device.status.device_id != device_id);
        if previous == self.devices.len() {
            return Err(PairingError::Rejected("device is unknown".to_owned()));
        }
        Ok(())
    }
}

/// Pairing-registry failure.
#[derive(Debug, Error)]
pub enum PairingError {
    /// Refreshing the latest Attention generation failed before submission.
    #[error(transparent)]
    Attention(#[from] crate::AttentionError),
    /// The device bearer does not identify an active pairing.
    #[error("device credential is invalid")]
    Unauthorized,
    /// Pairing input is malformed or a token is invalid/expired.
    #[error("pairing rejected: {0}")]
    Rejected(String),
    /// Registry filesystem operation failed.
    #[error("pairing storage failed: {0}")]
    Io(#[from] io::Error),
    /// Persisted registry data is malformed.
    #[error("pairing data is malformed: {0}")]
    Json(#[from] serde_json::Error),
    /// Registry locking was poisoned or could not be acquired within the bound.
    #[error("pairing registry lock is unavailable")]
    Lock,
}

/// Persistent owner of one-time tokens and revocable device credentials.
pub struct PairingRegistry {
    path: PathBuf,
    lock_path: PathBuf,
    lock_identity: FileIdentity,
    process_lock: Mutex<()>,
}

impl PairingRegistry {
    /// Open or initialize a pairing registry directory.
    ///
    /// # Errors
    ///
    /// Returns filesystem or malformed-state errors.
    pub fn open(directory: impl AsRef<Path>) -> Result<Self, PairingError> {
        Self::open_inner(directory.as_ref(), true)
    }

    // Offline revocation must never initialize missing pairing evidence.
    pub(crate) fn open_existing(directory: &Path) -> Result<Self, PairingError> {
        Self::open_inner(directory, false)
    }

    fn open_inner(directory: &Path, initialize: bool) -> Result<Self, PairingError> {
        if initialize {
            fs::create_dir_all(directory)?;
            set_private_permissions(directory, true)?;
        }
        let path = directory.join("pairing.json");
        let lock_path = directory.join("pairing.lock");
        let lock_file = if initialize {
            match PHONE_LOCKS.open_rw(&lock_path, true) {
                Ok(file) => file,
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                    PHONE_LOCKS.open_rw(&lock_path, false)?
                }
                Err(error) => return Err(error.into()),
            }
        } else {
            PHONE_LOCKS.open_rw(&lock_path, false)?
        };
        if initialize {
            set_private_permissions(&lock_path, false)?;
        }
        let lock_identity = FileIdentity::from_metadata(&lock_file.file()?.metadata()?)?;
        drop(lock_file);
        let registry = Self {
            path,
            lock_path,
            lock_identity,
            process_lock: Mutex::new(()),
        };
        {
            let _process_guard = registry.process_guard()?;
            let lock = registry.lock_file()?;
            let result = if registry.path.exists() {
                registry.load().map(|_| ())
            } else if initialize {
                registry.persist(&RegistryState {
                    schema_version: 4,
                    personal_send: Some(PersonalSend::Unbound {}),
                    ..RegistryState::default()
                })
            } else {
                Err(io::Error::new(io::ErrorKind::NotFound, "pairing registry is absent").into())
            };
            lock.release()?;
            result?;
        }
        Ok(registry)
    }

    // Serialize identity creation with the pairing record. A new identity is
    // bound before publication; a missing identity beside an established
    // pairing is not permission to replace it.
    pub(crate) fn with_personal_receiver<T, E: From<PairingError>>(
        &self,
        operation: impl FnOnce(bool) -> Result<(T, Option<String>), E>,
    ) -> Result<T, E> {
        let _process_guard = self.process_guard().map_err(E::from)?;
        let lock = self.lock_file().map_err(E::from)?;
        let result = (|| {
            let mut state = self.load().map_err(E::from)?;
            let unbound = matches!(state.personal_send, Some(PersonalSend::Unbound {}))
                && state.devices.is_empty()
                && state.pending.is_empty();
            let (identity, created_receiver) = operation(unbound)?;
            if let Some(receiver) = created_receiver {
                if !unbound {
                    return Err(E::from(PairingError::Rejected(
                        "receiver identity is unavailable".into(),
                    )));
                }
                state.personal_send = Some(PersonalSend::Eligible { receiver });
                lock.validate()
                    .map_err(PairingError::from)
                    .map_err(E::from)?;
                self.persist(&state).map_err(E::from)?;
            }
            lock.validate()
                .map_err(PairingError::from)
                .map_err(E::from)?;
            Ok(identity)
        })();
        lock.release()
            .map_err(PairingError::from)
            .map_err(E::from)?;
        result
    }

    // Schema 3 predates production Send; schema 4 needs an eligible receiver
    // recorded before publication. Persist the transition before creating data.
    pub(crate) fn begin_personal_send(
        &self,
        receiver: &str,
        generation: &str,
    ) -> Result<bool, PairingError> {
        self.with_state(true, |state| {
            let eligible = state.schema_version == 3 || matches!(&state.personal_send,
                Some(PersonalSend::Eligible { receiver: old_receiver }) if old_receiver == receiver);
            if !eligible {
                return Ok(false);
            }
            state.schema_version = 4;
            state.personal_send = Some(PersonalSend::Starting {
                receiver: receiver.into(),
                generation: generation.into(),
            });
            Ok(true)
        })
    }

    pub(crate) fn finish_personal_send(
        &self,
        receiver: &str,
        generation: &str,
    ) -> Result<(), PairingError> {
        self.with_state(true, |state| {
            if !matches!(&state.personal_send,
                Some(PersonalSend::Starting { receiver: old_receiver, generation: old_generation })
                if old_receiver == receiver && old_generation == generation)
            {
                return Err(PairingError::Rejected(
                    "personal Send initialization is unavailable".into(),
                ));
            }
            state.personal_send = Some(PersonalSend::Ready {
                receiver: receiver.into(),
                generation: generation.into(),
            });
            Ok(())
        })
    }

    pub(crate) fn personal_send_ready(
        &self,
        receiver: &str,
        generation: &str,
    ) -> Result<bool, PairingError> {
        self.with_state(false, |state| {
            Ok(matches!(&state.personal_send,
            Some(PersonalSend::Ready { receiver: old_receiver, generation: old_generation })
            if old_receiver == receiver && old_generation == generation))
        })
    }

    /// Issue one short-lived QR pairing offer.
    ///
    /// # Errors
    ///
    /// Rejects invalid URLs, identities, timestamps, and persistence errors.
    pub fn issue(
        &self,
        receiver_url: &str,
        receiver_identity_sha256: &str,
        now_ms: u64,
        ttl_ms: u64,
    ) -> Result<PairingOffer, PairingError> {
        let parsed_url = Url::parse(receiver_url).ok();
        let valid_url = parsed_url.as_ref().is_some_and(|url| {
            url.scheme() == "https"
                && url.host().is_some()
                && url.username().is_empty()
                && url.password().is_none()
                && (url.path().is_empty() || url.path() == "/")
                && url.query().is_none()
                && url.fragment().is_none()
        });
        if !valid_url || receiver_url.contains(char::is_whitespace) {
            return Err(PairingError::Rejected(
                "receiver URL must be a clean HTTPS base URL".to_owned(),
            ));
        }
        if receiver_identity_sha256.len() != 64
            || !receiver_identity_sha256
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit())
        {
            return Err(PairingError::Rejected(
                "receiver identity fingerprint must be hexadecimal".to_owned(),
            ));
        }
        if now_ms == 0 || ttl_ms == 0 {
            return Err(PairingError::Rejected(
                "pairing timestamps must be positive".to_owned(),
            ));
        }
        self.with_state(true, |state| {
            // Uppercase hex fits QR alphanumeric segments without changing entropy.
            let token = secret().to_ascii_uppercase();
            let expires_at_ms = now_ms.saturating_add(ttl_ms);
            state.pending.retain(|offer| offer.expires_at_ms > now_ms);
            state.pending.push(PendingOffer {
                token_sha256: hash(&token),
                expires_at_ms,
            });
            Ok(PairingOffer {
                version: 2,
                receiver_url: receiver_url.to_owned(),
                receiver_identity_sha256: receiver_identity_sha256.to_ascii_lowercase(),
                token,
                expires_at_ms,
            })
        })
    }

    /// Consume one offer and return a scoped credential exactly once.
    ///
    /// # Errors
    ///
    /// Rejects invalid, expired, or reused tokens and invalid names.
    pub fn consume(
        &self,
        token: &str,
        device_name: &str,
        now_ms: u64,
    ) -> Result<DeviceCredential, PairingError> {
        let device_name = device_name.trim();
        if device_name.is_empty()
            || device_name.len() > 80
            || device_name.chars().any(char::is_control)
        {
            return Err(PairingError::Rejected("device name is invalid".to_owned()));
        }
        self.with_state(true, |state| {
            let token_hash = hash(token);
            let matched = state
                .pending
                .iter()
                .position(|offer| offer.token_sha256 == token_hash && offer.expires_at_ms >= now_ms)
                .ok_or_else(|| {
                    PairingError::Rejected("pairing token is invalid or expired".to_owned())
                })?;
            state.pending.remove(matched);
            state.pending.retain(|offer| offer.expires_at_ms >= now_ms);

            let device_id = Uuid::new_v4().to_string();
            let credential = secret();
            state.devices.push(DeviceRecord {
                status: DeviceStatus {
                    device_id: device_id.clone(),
                    device_name: device_name.to_owned(),
                    paired_at_ms: now_ms,
                    last_delivery_at_ms: None,
                },
                credential_sha256: hash(&credential),
                notification: None,
            });
            Ok(DeviceCredential {
                device_id,
                device_name: device_name.to_owned(),
                credential,
            })
        })
    }

    // A damaged hash for an existing phone is not evidence of Forget.
    // Check both identifiers in one snapshot, including the negative case.
    pub(crate) fn check_pairing(&self, id: &str, credential: &str) -> Result<bool, PairingError> {
        self.with_state(false, |state| {
            let digest = hash(credential);
            let mut paired = false;
            for device in &state.devices {
                let stored = &device.credential_sha256;
                let same_id = device.status.device_id == id;
                let same_key = bool::from(stored.as_bytes().ct_eq(digest.as_bytes()));
                if same_id != same_key
                    || (paired && same_id)
                    || Uuid::parse_str(&device.status.device_id).is_err()
                    || stored.len() != 64
                    || !stored.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    return Err(PairingError::Rejected("inconsistent pairing".into()));
                }
                paired |= same_id;
            }
            Ok(paired)
        })
    }

    /// Authenticate a bearer and return its public device identifier.
    ///
    /// # Errors
    ///
    /// Returns lock failure.
    pub fn authenticate_device(&self, credential: &str) -> Result<Option<String>, PairingError> {
        self.with_authenticated_device(credential, |device| device.map(str::to_owned))
    }

    // Keep the pairing lock through a protected-delivery authority transition.
    // Callers that also need the phone-control lock acquire that lock first,
    // matching the workspace-forget operation's lock order.
    pub(crate) fn with_authenticated_device<R>(
        &self,
        credential: &str,
        operation: impl FnOnce(Option<&str>) -> R,
    ) -> Result<R, PairingError> {
        self.with_state(false, |state| {
            let credential_hash = hash(credential);
            let device = state.devices.iter().find_map(|device| {
                if bool::from(
                    device
                        .credential_sha256
                        .as_bytes()
                        .ct_eq(credential_hash.as_bytes()),
                ) {
                    Some(device.status.device_id.as_str())
                } else {
                    None
                }
            });
            Ok(operation(device))
        })
    }

    /// Persist a successful canonical delivery for one authenticated device.
    ///
    /// # Errors
    ///
    /// Rejects unknown devices or zero timestamps and returns persistence failures.
    pub fn record_delivery(&self, device_id: &str, now_ms: u64) -> Result<(), PairingError> {
        if now_ms == 0 {
            return Err(PairingError::Rejected(
                "delivery timestamp must be positive".to_owned(),
            ));
        }
        self.with_state(true, |state| {
            let device = state
                .devices
                .iter_mut()
                .find(|device| device.status.device_id == device_id)
                .ok_or_else(|| PairingError::Rejected("device is unknown".to_owned()))?;
            device.status.last_delivery_at_ms = Some(now_ms);
            Ok(())
        })
    }

    /// Revoke one device by its public identifier.
    ///
    /// # Errors
    ///
    /// Returns a rejection for an unknown identifier or a persistence failure.
    pub fn revoke(&self, device_id: &str) -> Result<(), PairingError> {
        self.with_state(true, |state| state.revoke(device_id))
    }

    // Serialize the last check with begin_personal_send, which records Starting
    // before publishing any evidence. Schema 3 predates personal Send.
    pub(crate) fn revoke_capture_only(
        &self,
        device_id: &str,
        receiver: &str,
    ) -> Result<(), PairingError> {
        self.with_state(true, |state| {
            let unused = match &state.personal_send {
                None => state.schema_version == 3,
                Some(PersonalSend::Unbound {}) => true,
                Some(PersonalSend::Eligible { receiver: bound }) => bound == receiver,
                Some(PersonalSend::Starting { .. } | PersonalSend::Ready { .. }) => false,
            };
            if !unused {
                return Err(PairingError::Rejected(
                    "admission cutoff is unavailable".into(),
                ));
            }
            state.revoke(device_id)
        })
    }

    /// Return public device status without credentials or hashes.
    ///
    /// # Errors
    ///
    /// Returns lock failure.
    pub fn status(&self) -> Result<PairingStatus, PairingError> {
        self.with_state(false, |state| {
            let mut devices = state
                .devices
                .iter()
                .map(|record| record.status.clone())
                .collect::<Vec<_>>();
            devices.sort_by(|left, right| left.device_id.cmp(&right.device_id));
            Ok(PairingStatus { devices })
        })
    }

    fn with_state<R>(
        &self,
        persist: bool,
        operation: impl FnOnce(&mut RegistryState) -> Result<R, PairingError>,
    ) -> Result<R, PairingError> {
        let _process_guard = self.process_guard()?;
        let lock = self.lock_file()?;
        let result = (|| {
            let mut state = self.load()?;
            let result = operation(&mut state)?;
            if persist {
                self.persist(&state)?;
            }
            Ok(result)
        })();
        lock.release()?;
        result
    }

    fn lock_file(&self) -> Result<PhoneLock, PairingError> {
        PHONE_LOCKS
            .acquire(&self.lock_path, self.lock_identity, LOCK_TIMEOUT)
            .map_err(|error| {
                if error.kind() == io::ErrorKind::WouldBlock {
                    PairingError::Lock
                } else {
                    error.into()
                }
            })
    }

    fn process_guard(&self) -> Result<MutexGuard<'_, ()>, PairingError> {
        let deadline = Instant::now() + LOCK_TIMEOUT;
        loop {
            match self.process_lock.try_lock() {
                Ok(guard) => return Ok(guard),
                Err(TryLockError::Poisoned(_)) => return Err(PairingError::Lock),
                Err(TryLockError::WouldBlock) => {
                    if Instant::now() >= deadline {
                        return Err(PairingError::Lock);
                    }
                    thread::sleep(LOCK_RETRY);
                }
            }
        }
    }

    fn load(&self) -> Result<RegistryState, PairingError> {
        let mut file = PHONE_LOCKS.open_read(&self.path)?;
        let mut value: serde_json::Value =
            serde_json::from_reader(BufReader::new(file.file_mut()?))?;
        let upgrading = value["schema_version"] == 2;
        if upgrading {
            // Retire token routing without losing pairings or confirmed generations.
            // Android must register its FID before any further delivery is allowed.
            if let Some(devices) = value["devices"].as_array_mut() {
                for device in devices {
                    if let Some(registration) = device
                        .get_mut("notification")
                        .and_then(serde_json::Value::as_object_mut)
                    {
                        if registration.contains_key("fid")
                            || !registration
                                .remove("token")
                                .as_ref()
                                .and_then(serde_json::Value::as_str)
                                .is_some_and(|token| {
                                    !token.is_empty()
                                        && token.len() <= 4096
                                        && token.bytes().all(|byte| byte.is_ascii_graphic())
                                })
                            || registration
                                .get("enabled")
                                .and_then(serde_json::Value::as_bool)
                                .is_none()
                        {
                            return Err(PairingError::Rejected(
                                "stored notification state is invalid".to_owned(),
                            ));
                        }
                        registration.insert("fid".into(), serde_json::Value::Null);
                        registration.insert("enabled".into(), false.into());
                    }
                }
            }
            value["schema_version"] = 3.into();
        }
        let state: RegistryState = serde_json::from_value(value)?;
        if !matches!(state.schema_version, 3 | 4)
            || (state.schema_version == 3 && state.personal_send.is_some())
        {
            return Err(PairingError::Rejected(
                "pairing registry version is unsupported".to_owned(),
            ));
        }
        notifications::validate_state(&state)?;
        if upgrading {
            self.persist(&state)?;
        }
        Ok(state)
    }

    fn persist(&self, state: &RegistryState) -> Result<(), PairingError> {
        let temporary = self
            .path
            .with_file_name(format!(".pairing-{}", Uuid::new_v4()));
        let result = (|| {
            let file = OpenOptions::new()
                .create_new(true)
                .write(true)
                .open(&temporary)?;
            set_private_permissions(&temporary, false)?;
            let mut writer = BufWriter::new(file);
            serde_json::to_writer_pretty(&mut writer, state)?;
            writer.write_all(b"\n")?;
            writer.flush()?;
            writer.get_ref().sync_all()?;
            fs::rename(&temporary, &self.path)?;
            File::open(self.path.parent().ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "pairing path has no parent")
            })?)?
            .sync_all()?;
            Ok(())
        })();
        if temporary.exists() {
            let _ = fs::remove_file(temporary);
        }
        result
    }
}

fn secret() -> String {
    format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple())
}

fn hash(value: &str) -> String {
    lower_hex(&Sha256::digest(value.as_bytes()))
}
