use super::*;
use louiselm_skills::{
    Digest,
    beads_mutation::{ApprovedBeadsMutations, BeadsEffect, BeadsRole},
    broker::{
        operator::{AuthorizationRequest, AuthorizationResponse, authorization},
        run_envelope::{RunAuthorization, RunEnvelope},
    },
    provider_request::{ApprovedProviderRequests, ReasoningEffort},
};

fn envelope(uid: u32) -> RunEnvelope {
    RunEnvelope {
        schema: "louiselm.broker.run-envelope/2".into(),
        run_id: "run".into(),
        envelope_id: "envelope".into(),
        envelope_revision: 1,
        controller_uid: uid,
        bead_scope: Some(ApprovedBeadsMutations {
            project_digest: Digest::of(b"project").to_string(),
            role: BeadsRole::Coordinator,
            issue_ids: vec!["louiselm-a".into()],
            effects: vec![BeadsEffect::CommentAdd],
            max_mutations: 1,
            expires_at_ms: 10_000,
        }),
        provider_requests: Some(ApprovedProviderRequests {
            disclosure_profile: louiselm_skills::provider_request::disclosure::profile_digest(),
            provider: "openai".into(),
            upstream: "https://api.openai.com/v1/responses".into(),
            addresses: vec!["127.0.0.1".parse().unwrap()],
            max_run_requests: 1,
            models: vec!["gpt-5.6-luna".into()],
            max_effort: ReasoningEffort::High,
            expires_at_ms: 10_000,
        }),
        skill_requests: None,
        commands: None,
        verification_plan_digest: Digest::of(b"plan").to_string(),
        max_sessions: 2,
        expires_at_ms: 10_000,
    }
}

#[test]
fn operator_authorization_checks_peer_identity_and_exact_run_digest() {
    for (wrong_digest, denied) in [(false, false), (true, false), (false, true), (true, true)] {
        let root = private_root();
        let path = root.path().join("inspect.sock");
        let uid = rustix::process::geteuid().as_raw();
        let server = OperatorServer::bind(&path, uid).unwrap();
        let mut approved = envelope(uid);
        if denied {
            approved.bead_scope = None;
            approved.provider_requests = None;
        }
        let expected = approved.clone();
        let request = AuthorizationRequest::Run {
            envelope: Box::new(approved.clone()),
        };
        let worker = thread::spawn(move || {
            server
                .serve_once(
                    |_, _| Err(InspectError::UnknownSession),
                    |_| panic!("not launch-input staging"),
                    |_, _| panic!("not verification control"),
                    |request| {
                        let AuthorizationRequest::Run { envelope } = request else {
                            panic!("wrong request")
                        };
                        assert_eq!(envelope.as_ref(), &expected);
                        let bytes = if wrong_digest {
                            b"other".to_vec()
                        } else {
                            envelope.canonical_bytes()
                        };
                        Ok(AuthorizationResponse::Run {
                            receipt: RunAuthorization {
                                schema: "louiselm.broker.run-authorization/1".into(),
                                run_id: envelope.run_id.clone(),
                                envelope_revision: envelope.envelope_revision,
                                envelope_digest: Digest::of(&bytes).to_string(),
                            },
                        })
                    },
                    |_, _| panic!("not dependencies"),
                    |_, _| panic!("not inspection"),
                    |_| panic!("not conformance"),
                    |_, _, _| panic!("not skill"),
                    |_, _| panic!("not Beads"),
                    |_, _| panic!("not retention"),
                    |_, _, _| panic!("not waiver"),
                    |_, _, _| panic!("not extension"),
                )
                .unwrap();
        });
        let result = authorization(&path, uid, &request, Duration::from_secs(2));
        worker.join().unwrap();
        assert_eq!(result.is_ok(), !wrong_digest, "{result:?}");
    }
    let root = private_root();
    let path = root.path().join("inspect.sock");
    let uid = rustix::process::geteuid().as_raw();
    let server = OperatorServer::bind(&path, uid + 1).unwrap();
    let worker = thread::spawn(move || {
        server
            .serve_once(
                |_, _| Err(InspectError::UnknownSession),
                |_| panic!("not launch-input staging"),
                |_, _| panic!("not verification control"),
                |_| panic!("foreign peer reached authorization"),
                |_, _| panic!("foreign peer reached dependencies"),
                |_, _| panic!("foreign peer reached inspection"),
                |_| panic!("foreign peer reached conformance"),
                |_, _, _| panic!("foreign peer reached skill"),
                |_, _| panic!("foreign peer reached Beads"),
                |_, _| panic!("foreign peer reached retention"),
                |_, _, _| panic!("foreign peer reached waiver"),
                |_, _, _| panic!("foreign peer reached extension"),
            )
            .unwrap();
    });
    assert!(matches!(
        authorization(
            &path,
            uid,
            &AuthorizationRequest::Run {
                envelope: Box::new(envelope(uid))
            },
            Duration::from_secs(2)
        ),
        Err(InspectError::AuthenticationRefused)
    ));
    worker.join().unwrap();
}

#[test]
fn provider_status_is_bound_to_the_exact_run_and_envelope() {
    use louiselm_skills::broker::provider_requests::{HoldReason, ProviderHold};
    for scenario in ["clear", "held", "wrong-run", "wrong-digest", "foreign-hold"] {
        let root = private_root();
        let path = root.path().join("inspect.sock");
        let uid = rustix::process::geteuid().as_raw();
        let server = OperatorServer::bind(&path, uid).unwrap();
        let digest = Digest::of(b"approved").to_string();
        let request = AuthorizationRequest::ProviderStatus {
            run_id: "run".into(),
            expected_envelope_digest: digest.clone(),
        };
        let worker = thread::spawn(move || {
            server.serve_once(
                |_, _| panic!("not lifecycle"),
                |_| panic!("not staging"),
                |_, _| panic!("not verification"),
                |request| {
                    assert!(matches!(request, AuthorizationRequest::ProviderStatus { run_id, expected_envelope_digest }
                        if run_id == "run" && expected_envelope_digest == &digest));
                    Ok(AuthorizationResponse::ProviderStatus {
                        run_id: if scenario == "wrong-run" { "other" } else { "run" }.into(),
                        envelope_digest: if scenario == "wrong-digest" { Digest::of(b"other").to_string() } else { digest.clone() },
                        hold: (scenario != "clear").then(|| ProviderHold {
                            run_id: if scenario == "foreign-hold" { "other" } else { "run" }.into(),
                            reason: HoldReason::Exhausted,
                            held_at_ms: 123,
                        }),
                    })
                },
                |_, _| panic!("not dependencies"),
                |_, _| panic!("not Session inspection"),
                |_| panic!("not conformance"),
                |_, _, _| panic!("not skills"),
                |_, _| panic!("not Beads"),
                |_, _| panic!("not retention"),
                |_, _, _| panic!("not waiver"),
                |_, _, _| panic!("not extension"),
            ).unwrap();
        });
        let result = authorization(&path, uid, &request, Duration::from_secs(2));
        worker.join().unwrap();
        if matches!(scenario, "clear" | "held") {
            assert!(matches!(
                result,
                Ok(AuthorizationResponse::ProviderStatus { .. })
            ));
        } else {
            assert!(matches!(result, Err(InspectError::StatusUnavailable)));
        }
    }
}

#[test]
fn rehearsal_preparation_refusals_are_closed_and_never_grants() {
    let parse = |s: &str| serde_json::from_str::<AuthorizationResponse>(s);
    let valid = r#"{"kind":"rehearsal_refused","check":"tracker_import","code":"refused"}"#;
    let response = parse(valid).unwrap();
    assert_eq!(serde_json::to_string(&response).unwrap(), valid);
    assert!(parse(&valid.replace("tracker_import", "private path")).is_err());
    assert!(parse(&valid.replace("\"refused\"", "\"private stderr\"")).is_err());
    assert!(parse(&valid.replace('}', ",\"plan\":{}}")).is_err());
}

#[test]
fn rehearsal_deadline_is_distinct_from_a_missing_broker() {
    use louiselm_skills::broker::rehearsal::Operation;
    use std::os::unix::net::UnixListener;
    let root = private_root();
    let path = root.path().join("inspect.sock");
    let uid = rustix::process::geteuid().as_raw();
    let request = AuthorizationRequest::Rehearsal {
        request: Box::new(Operation::Begin {
            selection: serde_json::json!({}),
            plugin_digest: Digest::of(b"plugin").to_string(),
            manifest_id: Digest::of(b"manifest").to_string(),
        }),
    };
    let send = || authorization(&path, uid, &request, Duration::from_millis(50));
    assert!(matches!(send(), Err(InspectError::BrokerUnavailable)));
    // A bound socket with no reader deterministically stalls the ready frame.
    let _listener = UnixListener::bind(&path).unwrap();
    let response = send().unwrap();
    assert_eq!(
        serde_json::to_string(&response).unwrap(),
        r#"{"kind":"rehearsal_refused","check":"transport","code":"timeout"}"#
    );
}
