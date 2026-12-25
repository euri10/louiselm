//! Signed discovery against disposable read-only Neovim peers.
#![allow(clippy::unwrap_used, reason = "isolated fixture assertions")]

use super::tests::{
    history_grant, history_period, post, signed_discovery, signed_discovery_payload,
};
use crate::{
    PairingRegistry,
    phone_control::{Service, fixed, socket::ControllerSocket},
};
use serde_json::{Value, json};
use std::{
    path::Path,
    process::{Child, Command, Stdio},
    sync::Arc,
    time::Duration,
};

struct Editor(Child);

impl Drop for Editor {
    fn drop(&mut self) {
        self.0.kill().unwrap();
        self.0.wait().unwrap();
    }
}

async fn until(mut ready: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(10), async {
        while !ready() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

async fn editor(root: &Path) -> Editor {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
    let child = Editor(
        Command::new(std::env::var_os("LOUISELM_TEST_NVIM").unwrap())
            .args(["--headless", "-i", "NONE", "-u", "NONE", "-l"])
            .arg(source.join("tests/fixtures/phone_roster.lua"))
            .env_clear()
            .env("HOME", root)
            .env("PATH", "/usr/bin:/bin")
            .env("LOUISELM_TEST_PROJECT", source)
            .stdin(Stdio::null())
            .spawn()
            .unwrap(),
    );
    until(|| root.join(format!("started-{}", child.0.id())).exists()).await;
    child
}

fn check_page(mut page: Value, index: usize) -> String {
    let examples: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/controller-list-v2.json"
    ))
    .unwrap();
    let example = &examples[index];
    let stamp = page["roster_stamp"].as_str().unwrap().to_owned();
    assert_ne!(fixed::<16>(&stamp).unwrap(), [0; 16]);
    page["roster_stamp"] = example["roster_stamp"].clone();
    page["operation_id"] = example["operation_id"].clone();
    if index == 1 {
        assert_eq!(page["controllers"].as_array().unwrap().len(), 1);
        page["controllers"] = example["controllers"].clone();
    }
    assert_eq!(&page, example);
    stamp
}

#[tokio::test]
#[ignore = "requires LOUISELM_TEST_NVIM pointing to headless Neovim"]
#[expect(
    clippy::too_many_lines,
    reason = "One signed discovery sequence compares stamps across editor loss, reconnect and receiver restart."
)]
async fn signed_editor_roster() {
    let root = tempfile::tempdir().unwrap();
    let root = root.path();
    let pairing = Arc::new(PairingRegistry::open(root.join("pairing")).unwrap());
    let receiver = "01".repeat(32);
    let offer = pairing
        .issue("https://192.168.1.2:7391", &receiver, 1000, 10000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1001).unwrap();
    let service =
        Service::open_without_registrar(&root.join("phone/grants"), &receiver, pairing.clone())
            .unwrap();
    let cap = root.join("capability");
    let hidden = root.join("hidden");
    let server = ControllerSocket::bind(
        &root.join("controller.sock"),
        &cap,
        service.controllers.clone(),
    )
    .await
    .unwrap();
    let task = tokio::spawn(server.serve());
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let (grant, period) =
        history_grant(&service, &app, &phone, &fixture, root, vec!["read".into()]).await;
    let page = async |op, after: &str| {
        let mut payload = [0; 17];
        payload[..16].copy_from_slice(&fixed::<16>(after).unwrap());
        payload[16] = 1;
        let req =
            signed_discovery_payload(&fixture, &grant, &period, &"00".repeat(16), 48, op, payload);
        let (code, reply) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &req.to_string(),
        )
        .await;
        assert_eq!(code, 200);
        assert_eq!(reply["operation_id"], req["request"]["operation_id"]);
        reply
    };
    let zero = "00".repeat(16);
    let ids = || service.controllers.list_after("", 50).unwrap();
    let cold = check_page(page(1, &zero).await, 0);
    let first = editor(root).await;
    until(|| ids().len() == 1).await;
    let id = ids().remove(0);
    assert!(!service.controllers.write_capable(&id));
    let live = check_page(page(2, &zero).await, 1);
    assert_ne!(live, cold);

    std::fs::rename(&cap, &hidden).unwrap();
    service.controllers.cut_controller(&id).unwrap();
    assert_ne!(check_page(page(3, &zero).await, 0), live);
    std::fs::rename(&hidden, &cap).unwrap();
    until(|| ids().len() == 1).await;
    assert_ne!(ids()[0], id);
    let reconnect = check_page(page(4, &zero).await, 1);
    assert_ne!(reconnect, live);

    let second = editor(root).await;
    until(|| ids().len() == 2).await;
    let both = page(5, &zero).await;
    let keys = ids();
    assert_eq!(both["next_after"], keys[0]);
    assert_eq!(both["controllers"], json!([keys[0]]));
    assert_ne!(both["roster_stamp"], reconnect);
    let next = page(6, &keys[0]).await;
    assert_eq!(next["controllers"], json!([keys[1]]));
    assert_eq!(next["roster_stamp"], both["roster_stamp"]);
    drop(first);
    until(|| ids().len() == 1).await;
    assert_ne!(check_page(page(7, &zero).await, 1), both["roster_stamp"]);

    std::fs::rename(&cap, &hidden).unwrap();
    let pending = editor(root).await;
    drop(second);
    until(|| ids().is_empty()).await;
    check_page(page(8, &zero).await, 0);
    std::fs::rename(&hidden, &cap).unwrap();
    until(|| ids().len() == 1).await;
    check_page(page(9, &zero).await, 1);
    drop(pending);
    until(|| ids().is_empty()).await;
    let stopped = check_page(page(10, &zero).await, 2);
    assert_ne!(stopped, cold);
    assert_eq!(stopped, check_page(page(11, &zero).await, 2));
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    drop(app);
    drop(service);

    // Reopen the same durable state. The old exit proof must not survive.
    let restarted =
        Service::open_without_registrar(&root.join("phone/grants"), &receiver, pairing).unwrap();
    let app = restarted.router();
    let period = history_period(&app, &phone, &fixture, &grant).await;
    let request = signed_discovery(&fixture, &grant, &period, &zero, 48, 12);
    let (_, reply) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    let fresh = check_page(reply, 0);
    assert_ne!(fresh, cold);
    assert_ne!(fresh, stopped);

    restarted.authority.disable(&phone.device_id).unwrap();
    let request = signed_discovery(&fixture, &grant, &period, &zero, 48, 13);
    let (_, refused) = post(
        app,
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_eq!(refused, json!({"v":1,"type":"error","code":"revoked"}));
}

// Give the two socket fixtures the same process-owned marker as Neovim.
#[cfg(target_os = "linux")]
pub(super) fn marker(socket: &Path) -> std::os::unix::net::UnixListener {
    use sha2::{Digest, Sha256};
    use std::os::{
        linux::net::SocketAddrExt,
        unix::net::{SocketAddr, UnixListener},
    };
    let name = format!(
        "louiselm-{}-{}-1",
        crate::hex::lower_hex(&Sha256::digest(socket.as_os_str().as_encoded_bytes())),
        std::process::id()
    );
    UnixListener::bind_addr(&SocketAddr::from_abstract_name(name).unwrap()).unwrap()
}
