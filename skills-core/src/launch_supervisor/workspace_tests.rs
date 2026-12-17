//! Production input resolution, including canonical ordering and exact launch binding.
#![allow(
    clippy::unwrap_used,
    reason = "Fixtures assert construction and refusal directly."
)]
use super::*;
use crate::{
    cache::CacheBase,
    registry::{
        AgentRegistration, EnvelopeRegistration, MeasuredFile, NetworkPolicy, Provider,
        RuntimePackage,
    },
    session_manifest::{SessionInputManifest, SessionInputs},
};

fn registry_file(root: &Path, name: &str, entries: &impl serde::Serialize) {
    fs::write(
        root.join(name),
        serde_json::to_vec(&serde_json::json!({
            "schema": crate::registry::REGISTRY_SCHEMA, "entries": entries,
        }))
        .unwrap(),
    )
    .unwrap();
}

fn registry_fixture(root: &Path) -> (Registry, AgentRegistration, RuntimePackage) {
    let runtime_root = root.join("runtime");
    fs::create_dir(&runtime_root).unwrap();
    for name in ["agent", "z", "a"] {
        fs::write(runtime_root.join(name), name.as_bytes()).unwrap();
    }
    fs::set_permissions(
        runtime_root.join("agent"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let agent = AgentRegistration {
        id: "agent".into(),
        provider: Provider::Fixed("fixture".into()),
        runtime_id: "runtime".into(),
        arguments: vec![],
        environment: std::collections::BTreeMap::new(),
        tool_integration: Some(crate::runtime_configuration::CONTRACT.into()),
        always_on_path: None,
        contained_always_on_path: None,
        native_instruction_paths: vec![],
    };
    let runtime = RuntimePackage {
        id: "runtime".into(),
        root: runtime_root,
        executable: "agent".into(),
        executable_sha256: Digest::of(b"agent").hex().into(),
        adapters: ["z", "a"]
            .into_iter()
            .map(|path| MeasuredFile {
                path: path.into(),
                sha256: Digest::of(path.as_bytes()).hex().into(),
            })
            .collect(),
        version: "1".into(),
        origin: "fixture".into(),
    };
    registry_file(root, "agents.json", &[&agent]);
    registry_file(root, "runtimes.json", &[&runtime]);
    registry_file(
        root,
        "envelopes.json",
        &[EnvelopeRegistration {
            id: "empty".into(),
            network: NetworkPolicy::Denied,
            description: "fixture".into(),
        }],
    );
    (Registry::open(root).unwrap(), agent, runtime)
}

fn manifest_fixture(
    root: &Path,
    agent: AgentRegistration,
    runtime: &RuntimePackage,
) -> SessionInputManifest {
    let snapshot = root.join("snapshot");
    fs::create_dir_all(snapshot.join("files")).unwrap();
    let bytes = format!(
        "{{\"schema\":\"louiselm.workspace.snapshot/1\",\"base_commit\":\"{}\",\"files\":[],\"selected\":[],\"changes\":[]}}",
        "a".repeat(40)
    );
    fs::write(snapshot.join("snapshot.json"), &bytes).unwrap();
    let cache = root.join("cache");
    fs::create_dir(&cache).unwrap();
    let identity = Digest::of(b"fixture").to_string();
    SessionInputManifest::build(SessionInputs {
        operator_profile: None,
        runtime_configuration_digest: Some(
            crate::runtime_configuration::resolve(&agent)
                .unwrap()
                .to_string(),
        ),
        agent: Some(agent),
        runtime: Some(runtime.measure().unwrap()),
        skills: Some(crate::session_manifest::SkillInputs::Enabled {
            generation_digest: identity.clone(),
            view_digest: identity.clone(),
        }),
        project_instructions: Some(vec![]),
        tool_schemas: Some(vec![]),
        plugin_schemas: Some(vec![]),
        source_snapshot_digest: Some(Digest::of(bytes.as_bytes()).to_string()),
        source_base_digest: Some(Digest::of(b"[]").to_string()),
        cache_base_digest: Some(CacheBase::capture(&cache).unwrap().digest().to_string()),
        policy_digest: Some(identity.clone()),
        isolation: Some(crate::session_manifest::IsolationIntent::new(
            crate::registry::NetworkPolicy::Denied,
        )),
        envelope_id: Some("empty".into()),
        envelope_revision: Some(1),
        acp_mcp_servers: Some(vec![]),
    })
    .unwrap()
}

#[test]
fn reuse_remeasures_both_the_new_selection_and_the_retained_publication() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let (_, agent, runtime) = registry_fixture(root);
    let manifest = manifest_fixture(root, agent, &runtime);
    let staged = root.join(manifest.digest().hex());
    let first = launch_inputs::stage(
        &manifest,
        &root.join("snapshot"),
        &root.join("cache"),
        None,
        &staged,
    )
    .unwrap();

    let next = root.join("next");
    fs::create_dir(&next).unwrap();
    let other = manifest_fixture(&next, manifest.agent.clone(), &runtime);
    let reuse = || {
        launch_inputs::reuse(
            &other,
            &next.join("snapshot"),
            &next.join("cache"),
            None,
            &staged,
        )
    };
    assert_eq!(other.digest(), manifest.digest());
    assert_eq!(
        serde_json::to_vec(&reuse().unwrap()).unwrap(),
        serde_json::to_vec(&first).unwrap()
    );
    for path in [next.join("cache/extra"), staged.join("cache/extra")] {
        fs::write(&path, b"changed").unwrap();
        assert!(matches!(
            reuse(),
            Err(WorkspaceError::Invalid("source or cache binding mismatch"))
        ));
        fs::remove_file(path).unwrap();
    }
}

#[test]
fn rehearsal_counts_every_new_private_tree_after_the_first_launch_input() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let (_, agent, runtime) = registry_fixture(root);
    let mut manifest = manifest_fixture(root, agent, &runtime);
    let cache = root.join("cache");
    fs::write(cache.join("first"), [0; 4097]).unwrap();
    fs::write(cache.join("second"), [1]).unwrap();
    manifest.cache_base_digest = CacheBase::capture(&cache).unwrap().digest().to_string();
    let output = root.join("staged");
    launch_inputs::stage(&manifest, &root.join("snapshot"), &cache, None, &output).unwrap();
    let inputs = launch_inputs::load(&output, &manifest.digest()).unwrap();

    // Each new launch uses three cache pages plus manifest and snapshot.json.
    // Each verification needs snapshot.json, inputs.json and two plan pages.
    assert_eq!(inputs.remaining_blocks(1, 4097, 4096).unwrap(), 4);
    assert_eq!(
        inputs.remaining_blocks(3, 4097, 4096).unwrap(),
        2 * 5 + 3 * 4
    );
}

#[test]
fn launch_loader_uses_canonical_runtime_and_rejects_foreign_bindings() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let (registry, agent, runtime) = registry_fixture(root);
    let manifest = manifest_fixture(root, agent, &runtime);
    let snapshot = root.join("snapshot");
    let cache = root.join("cache");
    let input_root = root.join("inputs");
    fs::DirBuilder::new()
        .mode(0o700)
        .create(&input_root)
        .unwrap();
    launch_inputs::stage(
        &manifest,
        &snapshot,
        &cache,
        None,
        &input_root.join(manifest.digest().hex()),
    )
    .unwrap();
    let mut request = LaunchRequest {
        schema: crate::launch::REQUEST_SCHEMA.into(),
        protocol_version: 1,
        request_id: "launch".into(),
        authorization_id: "approval".into(),
        session_id: "session".into(),
        run_id: "run".into(),
        agent_id: "agent".into(),
        envelope_id: "empty".into(),
        envelope_revision: 1,
        skills: manifest.skills.clone(),
        session_input_manifest_id: manifest.digest().to_string(),
    };
    let owner = (
        rustix::process::geteuid().as_raw(),
        rustix::process::getegid().as_raw(),
    );
    assert!(load(&input_root, owner, &request, &registry).is_ok());
    for changed in ["configuration", "added_tool", "added_plugin"] {
        let mut substituted = manifest.clone();
        match changed {
            "configuration" => {
                substituted.runtime_configuration_digest = Digest::of(b"substituted").to_string();
            }
            "added_tool" => substituted.tool_schemas.push(
                crate::session_manifest::MeasuredInput::from_bytes("tool.json", false, b"{}")
                    .unwrap(),
            ),
            _ => substituted.plugin_schemas.push(
                crate::session_manifest::MeasuredInput::from_bytes("plugin.json", false, b"{}")
                    .unwrap(),
            ),
        }
        launch_inputs::stage(
            &substituted,
            &snapshot,
            &cache,
            None,
            &input_root.join(substituted.digest().hex()),
        )
        .unwrap();
        let mut other = request.clone();
        other.session_input_manifest_id = substituted.digest().to_string();
        assert!(
            matches!(
                load(&input_root, owner, &other, &registry),
                Err(SupervisorError::ResolutionFailed)
            ),
            "{changed} must not widen the fixed integration"
        );
    }
    request.envelope_revision += 1;
    assert!(matches!(
        load(&input_root, owner, &request, &registry),
        Err(SupervisorError::ResolutionFailed)
    ));
    request.envelope_revision = manifest.envelope.revision;
    registry_file(
        root,
        "envelopes.json",
        &[EnvelopeRegistration {
            id: "empty".into(),
            network: NetworkPolicy::Brokered,
            description: "changed after preparation".into(),
        }],
    );
    let registry = Registry::open(root).unwrap();
    assert!(
        matches!(
            load(&input_root, owner, &request, &registry),
            Err(SupervisorError::ResolutionFailed)
        ),
        "registry policy drift must not broaden prepared isolation"
    );
}
