//! Pair only the temporary test device, as in `personal_phone_startup.rs`.
//! The normal QR command requires a non-loopback network profile.
#![forbid(unsafe_code)]

use louiselm_capture::{PairingRegistry, TlsIdentity};
use std::time::{SystemTime, UNIX_EPOCH};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let identity = TlsIdentity::load_or_create("tls")?;
    let registry = PairingRegistry::open("pairing")?;
    let now = u64::try_from(SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis())?;
    let offer = registry.issue(
        "https://localhost:7391",
        identity.public_key_sha256(),
        now,
        60_000,
    )?;
    let phone = registry.consume(&offer.token, "Checkout", now)?;
    std::fs::write("fixture-credential", phone.credential)?;
    println!("{} {}", phone.device_id, identity.public_key_sha256());
    Ok(())
}
