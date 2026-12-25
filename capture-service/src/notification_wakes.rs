//! Short-lived per-installation routing for collapsible, generation-only wakes.

use crate::{AttentionPhoneControl, AttentionSnapshot, PairingError, PairingRegistry};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

const LIMIT: usize = 50;
// Alerts are often opened hours later. A reference grants nothing without a signed read.
const LIFETIME_MS: u64 = 86_400_000;

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Wake {
    generation: u64,
    issued_ms: u64,
}

impl Wake {
    fn active(&self, now: u64) -> bool {
        now.checked_sub(self.issued_ms)
            .is_some_and(|age| age < LIFETIME_MS)
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Event {
    generation: u64,
    source: String,
    reference: String,
    target: Option<Box<AttentionPhoneControl>>,
}

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct WakeLog {
    wakes: Vec<Wake>,
    events: Vec<Event>,
}

#[derive(Serialize)]
pub(crate) struct WakeReference {
    generation: u64,
    pub(crate) reference: String,
}

fn valid_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        && id.bytes().any(|b| b != b'0')
}

impl WakeLog {
    pub(super) fn valid(&self) -> bool {
        self.wakes.len() <= LIMIT
            && self.events.len() <= LIMIT
            && self
                .wakes
                .iter()
                .all(|wake| wake.generation > 0 && wake.issued_ms > 0)
            && self
                .wakes
                .windows(2)
                .all(|pair| pair[0].generation < pair[1].generation)
            && self
                .events
                .windows(2)
                .all(|pair| pair[0].generation <= pair[1].generation)
            && self.events.iter().all(|event| {
                valid_id(&event.reference)
                    && Uuid::parse_str(&event.source).is_ok()
                    && event
                        .target
                        .as_ref()
                        .is_none_or(|t| valid_id(&t.controller_id) && valid_id(&t.subject_id))
                    && self
                        .wakes
                        .iter()
                        .any(|wake| wake.generation == event.generation)
                    && self.events.iter().all(|other| {
                        other.reference != event.reference || other.target == event.target
                    })
            })
    }

    // Called with the pairing lock held, before the durable attempt and any provider I/O.
    pub(super) fn bind(&mut self, snapshot: &AttentionSnapshot, now: u64) {
        let generation = snapshot.generation;
        if self
            .wakes
            .last()
            .is_some_and(|wake| wake.generation >= generation)
        {
            return;
        }
        self.wakes.retain(|wake| wake.active(now));
        self.wakes.push(Wake {
            generation,
            issued_ms: now,
        });
        self.wakes.drain(..self.wakes.len().saturating_sub(LIMIT));
        self.events.retain(|event| {
            self.wakes
                .iter()
                .any(|wake| wake.generation == event.generation)
        });
        for item in snapshot.items.iter().filter(|item| item.eligible) {
            if self
                .events
                .iter()
                .any(|event| event.source == item.source_operation_id)
            {
                continue;
            }
            let target = item
                .phone_control
                .clone()
                .filter(|t| valid_id(&t.controller_id) && valid_id(&t.subject_id));
            let reference = self
                .events
                .iter()
                .find(|event| target.is_some() && event.target == target)
                .map_or_else(
                    || Uuid::new_v4().simple().to_string(),
                    |event| event.reference.clone(),
                );
            self.events.push(Event {
                generation,
                source: item.source_operation_id.clone(),
                reference,
                target,
            });
            if self.events.len() > LIMIT {
                self.events.remove(0);
            }
        }
    }

    fn has_wake(&self, generation: u64, now: u64) -> bool {
        self.wakes
            .iter()
            .any(|wake| wake.generation == generation && wake.active(now))
    }
}

impl PairingRegistry {
    fn with_wakes<T>(
        &self,
        device: &str,
        read: impl FnOnce(&WakeLog) -> T,
    ) -> Result<Option<T>, PairingError> {
        self.with_state(false, |state| {
            Ok(state
                .devices
                .iter()
                .find(|entry| entry.status.device_id == device)
                .and_then(|entry| entry.notification.as_ref())
                .filter(|registration| registration.enabled)
                .map(|registration| read(&registration.log)))
        })
    }

    pub(crate) fn wake_references(
        &self,
        device: &str,
        generation: u64,
        now: u64,
    ) -> Result<Vec<WakeReference>, PairingError> {
        self.with_wakes(device, |log| {
            if !log.has_wake(generation, now) {
                return Vec::new();
            }
            let mut rows = Vec::new();
            for event in &log.events {
                if event.generation <= generation
                    && log.has_wake(event.generation, now)
                    && !rows.iter().any(|row: &WakeReference| {
                        row.reference == event.reference && row.generation == event.generation
                    })
                {
                    rows.push(WakeReference {
                        generation: event.generation,
                        reference: event.reference.clone(),
                    });
                }
            }
            rows
        })
        .map(Option::unwrap_or_default)
    }

    // A reference can cover several events. Require a later snapshot with
    // neither the original operation nor any condition for that exact target.
    // Ineligible items still wait. Missing and expired bindings prove nothing.
    pub(crate) fn cleared_notifications(
        &self,
        device: &str,
        references: &str,
        snapshot: &AttentionSnapshot,
        now: u64,
    ) -> Result<Vec<serde_json::Value>, PairingError> {
        self.with_wakes(device, |log| {
            let mut rows = Vec::new();
            for reference in references.as_bytes().as_chunks::<32>().0 {
                let Some(event) = log
                    .events
                    .iter()
                    .rev()
                    .find(|e| e.reference.as_bytes() == reference)
                else {
                    continue;
                };
                let Some(target) = event.target.as_deref() else {
                    continue;
                };
                if snapshot.generation <= event.generation
                    || !log.has_wake(event.generation, now)
                    || snapshot.items.iter().any(|item| {
                        item.phone_control.as_deref() == Some(target)
                            || log.events.iter().any(|e| {
                                e.reference == event.reference
                                    && e.source == item.source_operation_id
                            })
                    })
                {
                    continue;
                }
                rows.push(
                    serde_json::json!({"generation":event.generation,"reference":event.reference,
                    "controller_id":target.controller_id,"subject_id":target.subject_id}),
                );
            }
            rows
        })
        .map(Option::unwrap_or_default)
    }

    pub(crate) fn notification_target(
        &self,
        device: &str,
        generation: u64,
        reference: &str,
        now: u64,
    ) -> Result<Option<AttentionPhoneControl>, PairingError> {
        self.with_wakes(device, |log| {
            if !log.has_wake(generation, now) {
                return None;
            }
            log.events
                .iter()
                .find(|event| event.generation == generation && event.reference == reference)
                .and_then(|event| event.target.as_deref().cloned())
        })
        .map(Option::flatten)
    }
}
