//! Firebase client settings a paired phone needs to register for push.
//!
//! These are the public identifiers in Google's `google-services.json`. The
//! sender's service-account key is only compared by project and never returned.

use std::{collections::BTreeMap, fs::File, io::Read, path::Path};

use serde::{Deserialize, Serialize};
use thiserror::Error;

use super::auth::Credentials;

const MAX_SETTINGS_BYTES: u64 = 256 * 1024;

/// Reasons are safe to print: they name neither paths nor file content.
#[derive(Debug, Error, PartialEq, Eq)]
pub(crate) enum PushAppsError {
    #[error("the file cannot be read")]
    Unreadable,
    #[error("the file is not a valid google-services.json with an Android app")]
    Malformed,
    #[error("GOOGLE_APPLICATION_CREDENTIALS is not a usable service-account key")]
    Credentials,
    #[error("the app and GOOGLE_APPLICATION_CREDENTIALS belong to different Firebase projects")]
    ProjectMismatch,
}

/// Settings for one Android package, as the phone receives them.
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub(crate) struct PushApp {
    v: u8,
    project_id: String,
    sender_id: String,
    app_id: String,
    api_key: String,
}

/// Settings by Android package. Empty when push is off or not configured.
#[derive(Clone, Debug, Default)]
pub(crate) struct PushApps(BTreeMap<String, PushApp>);

// Google owns this format and adds fields, so unknown ones are ignored.
#[derive(Deserialize)]
struct Settings {
    project_info: Project,
    client: Vec<Client>,
}

#[derive(Deserialize)]
struct Project {
    project_number: String,
    project_id: String,
}

#[derive(Deserialize)]
struct Client {
    client_info: ClientInfo,
    #[serde(default)]
    api_key: Vec<ApiKey>,
}

#[derive(Deserialize)]
struct ClientInfo {
    mobilesdk_app_id: String,
    android_client_info: AndroidClient,
}

#[derive(Deserialize)]
struct AndroidClient {
    package_name: String,
}

#[derive(Deserialize)]
struct ApiKey {
    current_key: String,
}

impl PushApps {
    /// Read the client settings and check that the sender serves the same project.
    pub fn load(settings: &Path, credentials: &Path) -> Result<Self, PushAppsError> {
        let mut bytes = Vec::new();
        File::open(settings)
            .and_then(|file| file.take(MAX_SETTINGS_BYTES + 1).read_to_end(&mut bytes))
            .map_err(|_| PushAppsError::Unreadable)?;
        let sender = Credentials::load(credentials).map_err(|_| PushAppsError::Credentials)?;
        Self::parse(&bytes, &sender.project)
    }

    pub fn parse(bytes: &[u8], sender_project: &str) -> Result<Self, PushAppsError> {
        if bytes.len() as u64 > MAX_SETTINGS_BYTES {
            return Err(PushAppsError::Malformed);
        }
        let settings: Settings =
            serde_json::from_slice(bytes).map_err(|_| PushAppsError::Malformed)?;
        let project = settings.project_info;
        if project.project_id != sender_project {
            return Err(PushAppsError::ProjectMismatch);
        }
        if !digits(&project.project_number) {
            return Err(PushAppsError::Malformed);
        }
        let mut apps = BTreeMap::new();
        for client in settings.client {
            let app_id = client.client_info.mobilesdk_app_id;
            let api_key = client
                .api_key
                .into_iter()
                .next()
                .map(|key| key.current_key)
                .filter(|key| valid_api_key(key))
                .ok_or(PushAppsError::Malformed)?;
            let app = PushApp {
                v: 1,
                project_id: project.project_id.clone(),
                sender_id: project.project_number.clone(),
                app_id,
                api_key,
            };
            let package = client.client_info.android_client_info.package_name;
            if !valid_app_id(&app.app_id, &app.sender_id)
                || package.is_empty()
                || apps.insert(package, app).is_some()
            {
                return Err(PushAppsError::Malformed);
            }
        }
        if apps.is_empty() {
            return Err(PushAppsError::Malformed);
        }
        Ok(Self(apps))
    }

    pub fn get(&self, package: &str) -> Option<&PushApp> {
        self.0.get(package)
    }
}

fn digits(value: &str) -> bool {
    (1..=20).contains(&value.len()) && value.bytes().all(|b| b.is_ascii_digit())
}

fn valid_api_key(key: &str) -> bool {
    (20..=128).contains(&key.len())
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// `1:<project number>:android:<hex>`; Firebase derives the sender from it.
fn valid_app_id(app_id: &str, sender_id: &str) -> bool {
    app_id.len() <= 128
        && app_id
            .strip_prefix("1:")
            .and_then(|rest| rest.strip_prefix(sender_id))
            .and_then(|rest| rest.strip_prefix(":android:"))
            .is_some_and(|id| !id.is_empty() && id.bytes().all(|b| b.is_ascii_hexdigit()))
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Tests abort on fixture failure and assert the receiver's replies."
)]
mod tests {
    use std::sync::Arc;

    use axum::{
        body::{Body, to_bytes},
        http::{Request, StatusCode},
    };
    use serde_json::{Value, json};
    use tower::ServiceExt;

    use super::*;
    use crate::{PairingRegistry, Receiver, Store};

    const KEY: &str = "AIzaFixture-Key_000000000000000000000";

    fn client(package: &str, app: &str) -> Value {
        json!({"client_info": {"mobilesdk_app_id": app,
                "android_client_info": {"package_name": package}},
            "oauth_client": [], "api_key": [{"current_key": KEY}], "services": {}})
    }

    fn settings() -> Value {
        json!({"project_info": {"project_number": "123456789", "project_id": "fixture-project",
                "storage_bucket": "fixture-project.example"},
            "client": [client("dev.louiselm.capture", "1:123456789:android:0a1b2c"),
                client("dev.louiselm.capture.qa", "1:123456789:android:3d4e5f")],
            "configuration_version": "1"})
    }

    fn parse(value: &Value) -> Result<PushApps, PushAppsError> {
        PushApps::parse(value.to_string().as_bytes(), "fixture-project")
    }

    #[test]
    fn malformed_and_foreign_settings_are_refused() {
        assert!(parse(&settings()).is_ok());
        assert_eq!(
            PushApps::parse(settings().to_string().as_bytes(), "another-project").unwrap_err(),
            PushAppsError::ProjectMismatch
        );
        for (pointer, value) in [
            ("/project_info/project_number", json!("12x")),
            ("/project_info/project_number", json!("")),
            ("/client", json!([])),
            ("/client/0/api_key", json!([])),
            (
                "/client/0/api_key/0/current_key",
                json!("has space 00000000000000"),
            ),
            (
                "/client/0/client_info/mobilesdk_app_id",
                json!("1:999:android:0a"),
            ),
            (
                "/client/0/client_info/mobilesdk_app_id",
                json!("1:123456789:ios:0a"),
            ),
            (
                "/client/0/client_info/android_client_info/package_name",
                json!("dev.louiselm.capture.qa"),
            ),
        ] {
            let mut changed = settings();
            *changed.pointer_mut(pointer).unwrap() = value;
            assert_eq!(
                parse(&changed).unwrap_err(),
                PushAppsError::Malformed,
                "{pointer}"
            );
        }
        assert_eq!(
            PushApps::parse(b"not json", "fixture-project").unwrap_err(),
            PushAppsError::Malformed
        );
        let huge = vec![b' '; usize::try_from(MAX_SETTINGS_BYTES).unwrap() + 1];
        assert_eq!(
            PushApps::parse(&huge, "fixture-project").unwrap_err(),
            PushAppsError::Malformed
        );
    }

    #[test]
    fn unreadable_files_say_which_one_to_fix() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("google-services.json");
        let missing = root.path().join("missing");
        assert_eq!(
            PushApps::load(&file, &missing).unwrap_err(),
            PushAppsError::Unreadable
        );
        std::fs::write(&file, settings().to_string()).unwrap();
        assert_eq!(
            PushApps::load(&file, &missing).unwrap_err(),
            PushAppsError::Credentials
        );
    }

    #[tokio::test]
    async fn only_a_paired_phone_gets_the_settings_of_its_package() {
        let root = tempfile::tempdir().unwrap();
        let registry = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = registry
            .issue("https://192.0.2.1:7391", &"a".repeat(64), 1_000, 60_000)
            .unwrap();
        let device = registry.consume(&offer.token, "phone", 2_000).unwrap();
        let receiver = || {
            Receiver::new(
                Store::new(root.path().join("captures")).unwrap(),
                registry.clone(),
                root.path().join("uploads"),
                &"a".repeat(64),
            )
            .unwrap()
            .with_notifications()
        };
        let get = |router: axum::Router, package: &str, credential: Option<&str>| {
            let mut request = Request::get(format!("/v1/attention/app/{package}"));
            if let Some(credential) = credential {
                request = request.header("authorization", format!("Bearer {credential}"));
            }
            let request = request.body(Body::empty()).unwrap();
            async move {
                let response = router.oneshot(request).await.unwrap();
                let status = response.status();
                (status, to_bytes(response.into_body(), 4096).await.unwrap())
            }
        };
        let configured = receiver()
            .with_push_apps(parse(&settings()).unwrap())
            .router();
        let paired = Some(device.credential.as_str());
        let (status, body) = get(configured.clone(), "dev.louiselm.capture", paired).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            serde_json::from_slice::<Value>(&body).unwrap(),
            json!({"v": 1, "project_id": "fixture-project", "sender_id": "123456789",
                "app_id": "1:123456789:android:0a1b2c", "api_key": KEY})
        );
        for (router, package, credential, expected) in [
            (
                &configured,
                "dev.louiselm.capture",
                None,
                StatusCode::UNAUTHORIZED,
            ),
            (
                &configured,
                "dev.louiselm.capture",
                Some("0000"),
                StatusCode::UNAUTHORIZED,
            ),
            (&configured, "dev.other", None, StatusCode::UNAUTHORIZED),
            (&configured, "dev.other", paired, StatusCode::NOT_FOUND),
            (
                &receiver().router(),
                "dev.louiselm.capture",
                paired,
                StatusCode::NOT_FOUND,
            ),
        ] {
            let (status, body) = get(router.clone(), package, credential).await;
            assert_eq!(status, expected);
            assert!(!String::from_utf8_lossy(&body).contains(KEY));
        }
        registry.revoke(&device.device_id).unwrap();
        let (status, _) = get(configured, "dev.louiselm.capture", paired).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
    }
}
