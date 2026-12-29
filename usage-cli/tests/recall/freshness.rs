//! Synthetic order. Frame shapes and provenance in transcript/tests/proxy.rs.
use super::{Fixture, Value, fs, json};
use rusqlite::Connection;
use std::{io::Write, os::unix::fs::OpenOptionsExt};

fn append(f: &Fixture, bytes: &str) {
    fs::OpenOptions::new()
        .append(true)
        .open(f.0.join("proxy/sessions/demo/log.jsonl"))
        .unwrap()
        .write_all(bytes.as_bytes())
        .unwrap();
}

fn chunk(text: &str) -> String {
    format!(
        "{}\n",
        json!({"kind":"frame","session_id":"demo","payload":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}}}})
    )
}

fn events(f: &Fixture) -> Value {
    f.recall(&["show", "session", "acp:demo"], 0)["rows"].clone()
}

fn opencode(f: &Fixture) -> Connection {
    let dir = f.0.join(".local/share/opencode");
    fs::create_dir_all(&dir).unwrap();
    let db = Connection::open(dir.join("opencode.db")).unwrap();
    db.execute_batch(
        r#"
        CREATE TABLE session(id TEXT,directory TEXT,parent_id TEXT);
        CREATE TABLE message(id TEXT,session_id TEXT,data TEXT);
        CREATE TABLE part(id TEXT,message_id TEXT,session_id TEXT,data TEXT,time_created INTEGER);
        INSERT INTO session VALUES('s','/demo',NULL);
        INSERT INTO message VALUES('m','s','{"role":"assistant"}');
        INSERT INTO part VALUES('p1','m','s','{"type":"step-start"}',1),
            ('p2','m','s','{"type":"text","text":"gardenpeas"}',2),
            ('p3','m','s','{"type":"text","text":"cherries"}',3);
    "#,
    )
    .unwrap();
    db
}

#[test]
fn opencode_default_is_retained_only_after_indexing() {
    let f = Fixture::new();
    let index = ["index", "--all"];
    assert_eq!(f.recall(&index, 4)["coverage"]["sources"], 0);
    drop(opencode(&f));
    f.recall(&index, 0);
    let db = f.0.join(".local/share/opencode/opencode.db");
    let saved = f.0.join("saved.db");
    fs::rename(&db, &saved).unwrap();
    let removed = f.recall(&index, 0);
    assert_eq!(removed["coverage"]["retained"], 1);
    assert_eq!(f.recall(&["sources"], 0)["rows"][0]["state"], "retained");
    assert_eq!(
        f.recall(&["search", "gardenpeas"], 0)["rows"][0]["event_id"],
        "opencode:s:1"
    );
    assert_eq!(f.recall(&index, 0)["generation"], removed["generation"]);
    fs::rename(saved, db).unwrap();
    assert_eq!(f.recall(&index, 0)["coverage"]["retained"], 0);
    assert_eq!(f.recall(&["sources"], 0)["rows"][0]["state"], "indexed");
}

#[test]
fn opencode_refresh_tracks_silent_parts_in_citations_and_newest() {
    let f = Fixture::new();
    let db = opencode(&f);
    let index = ["index", "--all"];
    f.recall(&index, 0);
    let sources = f.recall(&["sources"], 0);
    let id = sources["rows"][0]["id"].as_str().unwrap();
    for (change, count, line) in [
        ("DELETE FROM part WHERE id='p1'", 2, 1),
        (
            r#"INSERT INTO part VALUES('p1','m','s','{"type":"step-start"}',1)"#,
            3,
            2,
        ),
        ("UPDATE part SET time_created=4 WHERE id='p1'", 3, 1),
        ("DELETE FROM part WHERE id='p1'", 2, 1),
    ] {
        db.execute(change, []).unwrap();
        let refresh = f.recall(&index, 0);
        let search = ["search", "gardenpeas"];
        let hit = f.recall(&search, 0);
        let rebuilt = f.recall(&["index", "--rebuild"], 0);
        assert_eq!(hit["rows"], f.recall(&search, 0)["rows"], "{change}");
        assert_eq!(hit["rows"][0]["citation"]["line"], line);
        assert_eq!(refresh["newest"], rebuilt["newest"]);
        assert_eq!(refresh["newest"][id], count);
        assert_eq!(f.recall(&index, 0)["generation"], rebuilt["generation"]);
    }
}

#[test]
fn gemini_completion_replaces_the_running_message_in_place() {
    let f = Fixture::new();
    let mut rows = vec![
        json!({"sessionId":"journal"}),
        json!({"type":"gemini","id":"m1","content":"question","toolCalls":[
            {"id":"tool1","name":"shell","args":{},"status":"running"}
        ]}),
    ];
    let write = |rows: &[Value]| f.log("gemini", "session-test.jsonl", rows);
    let source = write(&rows);
    let index = ["index", "--source", &source];
    f.recall(&index, 0);
    rows.push(json!({"type":"gemini","id":"m1","content":"pineapple","toolCalls":[
        {"id":"tool1","name":"shell","args":{},"status":"success","result":[{"text":"clementines"}]}
    ]}));
    write(&rows);
    let show = ["show", "session", "gemini:journal"];
    for args in [&index[..], &["index", "--rebuild"]] {
        let result = f.recall(args, 0);
        for word in ["pineapple", "clementines"] {
            let hits = f.recall(&["search", word], 0);
            assert_eq!(hits["rows"].as_array().unwrap().len(), 1, "{word}");
            assert_eq!(hits["rows"][0]["citation"]["line"], 3);
        }
        assert_eq!(f.recall(&["search", "question"], 0)["rows"], json!([]));
        assert_eq!(f.recall(&show, 0)["rows"].as_array().unwrap().len(), 3);
        assert_eq!(f.recall(&index, 0)["generation"], result["generation"]);
    }

    rows.push(json!({"type":"user","id":"m2","content":"next"}));
    rows.push(rows[2].clone());
    write(&rows);
    f.recall(&index, 0);
    let updated = f.recall(&show, 0);
    let messages = updated["rows"].as_array().unwrap();
    assert_eq!(messages.len(), 4);
    assert_eq!(messages[2]["text"], "clementines");
    assert_eq!(messages[2]["citation"]["line"], 5);
    assert_eq!(messages[3]["text"], "next");

    rows.push(json!({"$set":{"messages":[rows[3]]}}));
    write(&rows);
    f.recall(&index, 0);
    let reset = f.recall(&show, 0);
    assert_eq!(reset["rows"].as_array().unwrap().len(), 1);
    assert_eq!(reset["rows"][0]["text"], "next");
}

#[test]
fn gemini_document_cites_each_message_in_the_original_file() {
    let f = Fixture::new();
    let document = r#"{
  "sessionId": "gem",
  "metadata": {"messages":[{"content":"peartree"}]},
  "messages": [
    {"id":"m1","type":"user","content":"orchard"},
    {
      "id":"m2","type":"gemini",
      "content":"peartree"
    }
  ]
}"#;
    let path = f.0.join("session-test.json");
    let source = format!("gemini={}", path.display());
    let index = ["index", "--source", &source];
    fs::write(&path, document).unwrap();
    f.recall(&index, 0);
    let show = ["show", "gemini:gem:2"];
    let hits = f.recall(&["search", "peartree"], 0);
    assert_eq!(hits["rows"][0]["event_id"], "gemini:gem:2");
    assert_eq!(hits["rows"][0]["citation"]["line"], 6);
    assert_eq!(f.recall(&show, 0)["rows"][0]["citation"]["line"], 6);
    assert_eq!(
        f.recall(&["show", "gemini:gem:1"], 0)["rows"][0]["citation"]["line"],
        5
    );
    fs::write(path, document.replace('\n', "")).unwrap();
    f.recall(&index, 0);
    assert_eq!(f.recall(&show, 0)["rows"][0]["citation"]["line"], 1);
}

#[test]
fn restored_directory_clears_only_its_missing_warning_in_both_indexes() {
    let f = Fixture::new();
    let root = f.0.join("late");
    let source = format!("codex={}", root.display());
    let index = ["index", "--source", &source];
    f.recall(&index, 4);
    f.ok(&index);
    fs::create_dir(&root).unwrap();
    let file = f.log("codex", "late/sample.jsonl", &[
        json!({"type":"session_meta","payload":{"id":"s"}}),
        json!({"type":"response_item","payload":{"type":"message","role":"user","content":"mulberry"}}),
    ]);
    let only_file = ["index", "--source", &file];
    f.recall(&only_file, 4);
    f.ok(&only_file);
    f.recall(&["index", "--rebuild", "--dry-run", "--source", &source], 0);
    let warnings = || {
        let rows = |v: Value| {
            v["rows"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|s| s["state"] == "missing" && s["path"] == root.to_str().unwrap())
                .count()
        };
        (rows(f.ok(&["sources"])), rows(f.recall(&["sources"], 0)))
    };
    assert_eq!(warnings(), (1, 1));
    let usage = f.ok(&index);
    assert_eq!(usage["coverage"]["partial_or_unavailable_sources"], 0);
    let recall = f.recall(&index, 0);
    assert_eq!(warnings(), (0, 0));
    assert_eq!(recall["coverage"]["state"], "indexed");
    assert_eq!(f.ok(&index)["generation"], usage["generation"]);
    assert_eq!(f.recall(&index, 0)["generation"], recall["generation"]);
    fs::rename(&root, f.0.join("moved")).unwrap();
    assert_eq!(f.run(&index).status.code(), Some(4));
    assert_eq!(f.recall(&index, 4)["coverage"]["retained"], 1);
    assert_eq!(warnings(), (1, 1));
    assert_eq!(
        f.recall(&["search", "mulberry"], 0)["rows"][0]["session_id"],
        "codex:s"
    );
    assert_eq!(
        f.ok(&["sources", "--state", "missing_retained_snapshot"])["rows"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn one_body_serves_both_search_indexes() {
    let f = Fixture::new();
    let src = f.proxy();
    let index = ["index", "--source", &src];
    let body = "indigo telescope horizon";
    append(&f, &chunk(body));
    f.recall(&index, 0);
    for query in ["telescope", "lesco"] {
        let hits = f.recall(&["search", query], 0);
        assert_eq!(hits["rows"][0]["event_id"], "acp:demo:7");
        assert!(hits["rows"][0]["snippet"].as_str().unwrap().contains(query));
    }
    let bytes = fs::read(f.0.join("private/recall.db")).unwrap();
    assert_eq!(
        bytes
            .windows(body.len())
            .filter(|w| *w == body.as_bytes())
            .count(),
        1
    );

    let path = f.0.join("proxy/sessions/demo/log.jsonl");
    let edited = fs::read_to_string(&path).unwrap().replace(body, "compass");
    fs::write(path, edited).unwrap();
    f.recall(&index, 0);
    for query in ["telescope", "lesco"] {
        assert_eq!(f.recall(&["search", query], 0)["rows"], json!([]));
    }
    assert_eq!(
        f.recall(&["search", "ompa"], 0)["rows"][0]["event_id"],
        "acp:demo:7"
    );
}

#[test]
fn append_tail_and_hash_failure() {
    let f = Fixture::new();
    let src = f.proxy();
    let index = ["index", "--source", &src];
    let first = f.recall(&index, 0);
    assert_eq!(f.recall(&index, 0)["generation"], first["generation"]);
    let path = f.0.join("proxy/sessions/demo/log.jsonl");
    let db = Connection::open(f.0.join("private/recall.db")).unwrap();
    db.execute_batch("CREATE TRIGGER protect_prefix BEFORE DELETE ON events WHEN old.ordinal<=6 BEGIN SELECT RAISE(ABORT,'rewrote prefix'); END;").unwrap();
    let next = chunk("world");
    append(&f, &(chunk("hello ") + &next[..32]));
    let partial = f.recall(&index, 4);
    assert_eq!(partial["changes"]["appended"], 1);
    assert_eq!(events(&f)[6]["text"], "hello ");
    assert_eq!(f.recall(&index, 4)["generation"], partial["generation"]);
    append(&f, &next[32..]);
    f.recall(&index, 0);
    assert_eq!(events(&f)[6]["text"], "hello world");
    db.execute_batch("DROP TRIGGER protect_prefix").unwrap();
    append(
        &f,
        "{\"kind\":\"frame\",\"session_id\":\"demo\",\"payload\":{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"t\",\"rawOutput\":\" again\"}}}}\n",
    );
    f.recall(&index, 0);
    let joined = events(&f);
    assert_eq!(joined[3]["text"], "violet again");
    f.recall(&["index", "--rebuild", "--source", &src], 0);
    assert_eq!(events(&f), joined);
    let edit = fs::read_to_string(&path)
        .unwrap()
        .replace("report", "newest");
    fs::write(&path, edit + &chunk("more")).unwrap();
    assert_eq!(f.recall(&index, 0)["changes"]["prefix_mismatch"], 1);
    assert_eq!(events(&f)[4]["text"], "newest");
    fs::write(&path, chunk("short")).unwrap();
    assert_eq!(f.recall(&index, 0)["changes"]["truncated"], 1);
    assert_eq!(events(&f).as_array().unwrap().len(), 1);
}

#[test]
fn append_updates_only_affected_mirrors() {
    let f = Fixture::new();
    let proxy = f.proxy();
    let message = |session: &str, body: &str| json!({"sessionId":session,"type":"assistant","message":{"content":body}});
    let native = f.log("claude", "native.jsonl", &[message("demo", "violet found")]);
    let index = ["index", "--source", &proxy, "--source", &native];
    let mirrors = || f.recall(&index, 0)["coverage"]["mirrors"].clone();
    assert_eq!(mirrors(), 1);
    let db = Connection::open(f.0.join("private/recall.db")).unwrap();
    db.execute_batch(
        "CREATE TRIGGER protect_mirror BEFORE DELETE ON mirrors
         BEGIN SELECT RAISE(ABORT,'rewrote unrelated mirror'); END;",
    )
    .unwrap();
    let mut file = fs::OpenOptions::new()
        .append(true)
        .open(f.0.join("native.jsonl"))
        .unwrap();
    writeln!(file, "{}", message("other", "violet found")).unwrap();
    assert_eq!(mirrors(), 1);
    db.execute_batch("DROP TRIGGER protect_mirror").unwrap();

    // Both sides can append. Extending an open message breaks its old pairing.
    append(&f, &chunk("violet found"));
    assert_eq!(mirrors(), 1);
    writeln!(file, "{}", message("demo", "violet found")).unwrap();
    assert_eq!(mirrors(), 2);
    append(&f, &chunk(" again"));
    assert_eq!(mirrors(), 1);
    let hits = || f.recall(&["search", "again"], 0)["rows"].clone();
    let incremental = hits();
    assert_eq!(incremental[0]["event_id"], "acp:demo:7");
    let rebuilt = f.recall(&["index", "--rebuild"], 0);
    assert_eq!(rebuilt["coverage"]["mirrors"], 1);
    assert_eq!(hits(), incremental);
}

#[test]
fn secrets_never_enter_sqlite() {
    let f = Fixture::new();
    let src = f.proxy();
    let samples = [
        ("sk-fixtureOpenAI123", "fixtureOpenAI123"),
        ("sk-svcacct-serviceFake456", "serviceFake456"),
        ("ghp_fixtureGitHub123", "fixtureGitHub123"),
        ("AKIAEXAMPLEXYZ123456", "EXAMPLEXYZ123456"),
        ("ASIAFAKESTSTOKEN1234", "FAKESTSTOKEN1234"),
        (
            "Authorization: bEaReR abc.bearerFake789+/==",
            "bearerFake789",
        ),
        (
            "-----BEGIN RSA PRIVATE KEY-----\nprivateFake321\n-----END RSA PRIVATE KEY-----",
            "privateFake321",
        ),
        ("export KEY='example envFake111 value'", "envFake111"),
        ("AWS_SECRET_ACCESS_KEY=awsFake567/abc+", "awsFake567"),
        ("MY_PASSWORD=passFake888", "passFake888"),
        ("DEPLOY_VALUE=envFake222", "envFake222"),
        (
            "PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\nkeyFake555\n-----END OPENSSH PRIVATE KEY-----",
            "keyFake555",
        ),
        ("TOKEN=Bearer nestedFake333", "nestedFake333"),
        ("KEY=secret", "secret"),
    ];
    // Fail on the first attempt to bind a secret, even if later deleted.
    f.recall(&["index", "--source", &src], 0);
    let path = f.0.join("private/recall.db");
    let db = Connection::open(&path).unwrap();
    let forbidden = samples
        .iter()
        .map(|(_, needle)| {
            // Keep the marker itself out of the trigger definition on disk.
            let (prefix, suffix) = needle.split_at(3);
            format!("instr(new.body,'{prefix}'||'{suffix}')")
        })
        .collect::<Vec<_>>()
        .join(" OR ");
    db.execute_batch(&format!("CREATE TRIGGER reject_raw BEFORE INSERT ON events WHEN {forbidden} OR instr(new.body,'streamFake'||'999') BEGIN SELECT RAISE(ABORT,'raw body'); END;")).unwrap();
    let body = samples
        .iter()
        .map(|(s, _)| *s)
        .collect::<Vec<_>>()
        .join("\n");
    append(&f, &chunk(&format!("visible {body}\nsk-svcacct-split")));
    let native = f.log("claude","native.jsonl",&[json!({
        "sessionId":"n","type":"user","message":{"content":[
            {"type":"tool_result","content":body},
            {"type":"tool_use","id":"abc","name":"shell","input":{"command":format!("show\n{body}")}}
        ]}
    })]);
    let index = ["index", "--source", &src, "--source", &native];
    f.recall(&index, 0);
    append(&f, &chunk("streamFake999 end"));
    f.recall(&index, 0);
    db.execute_batch("DROP TRIGGER reject_raw").unwrap();
    let bytes = fs::read(&path).unwrap();
    assert_eq!(
        f.recall(&["search", "visible"], 0)["rows"][0]["event_id"],
        "acp:demo:7"
    );
    for (_, needle) in samples.into_iter().chain([("", "streamFake999")]) {
        assert!(
            !bytes.windows(needle.len()).any(|w| w == needle.as_bytes()),
            "leaked {needle}"
        );
        for table in ["words", "grams"] {
            let hits: i64 = db
                .query_row(
                    &format!("SELECT count(*) FROM {table} WHERE {table} MATCH ?"),
                    [needle],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(hits, 0);
        }
    }
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM events WHERE body LIKE '%[REDACTED]%'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        3
    );
}

#[test]
fn preview_version_and_retention() {
    let f = Fixture::new();
    let src = f.proxy();
    let db = f.0.join("private/recall.db");
    let preview = ["index", "--source", &src, "--rebuild", "--dry-run"];
    assert_eq!(f.recall(&preview, 0)["changes"]["events_after"], 6);
    assert!(!db.exists());
    let index = ["index", "--source", &src];
    f.recall(&index, 0);
    append(&f, &chunk("extra"));
    let before = fs::read(&db).unwrap();
    let plan = f.recall(&["index", "--rebuild", "--dry-run"], 0);
    assert_eq!(plan["changes"]["events_before"], 6);
    assert_eq!(plan["changes"]["events_after"], 7);
    assert_eq!(fs::read(&db).unwrap(), before);
    f.recall(&["index", "--rebuild"], 0);
    assert_eq!(events(&f)[6]["text"], "extra");
    Connection::open(&db)
        .unwrap()
        .execute("UPDATE meta SET value=0 WHERE key='redaction_version'", [])
        .unwrap();
    f.recall(&["search", "extra"], 3);
    assert_eq!(f.recall(&index, 0)["changes"]["redaction_changed"], 2);
    fs::remove_file(f.0.join("proxy/sessions/demo/log.jsonl")).unwrap();
    assert_eq!(f.recall(&index, 0)["coverage"]["retained"], 1);
    f.recall(&["index", "--rebuild"], 0);
    assert_eq!(events(&f)[6]["text"], "extra");
    Connection::open(&db)
        .unwrap()
        .execute_batch(
            "UPDATE meta SET value=0 WHERE key='redaction_version';
        UPDATE events SET body='sk-oldFixtureSecret' WHERE ordinal=7;",
        )
        .unwrap();
    f.recall(&index, 0);
    assert_eq!(events(&f)[6]["text"], "[REDACTED]");
    assert_eq!(f.recall(&["search", "extra"], 0)["rows"], json!([]));
    for query in ["oldFixtureSecret", "FixtureSec"] {
        assert_eq!(f.recall(&["search", query], 0)["rows"], json!([]));
    }
    for query in ["REDACTED", "DACT"] {
        let hits = f.recall(&["search", query], 0);
        assert_eq!(hits["rows"][0]["snippet"], "[REDACTED]");
    }
    assert!(
        f.recall(&["sources"], 0)["rows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["state"] == "retained")
    );
}

#[test]
fn forget_mirrors_until_explicit_allow() {
    let f = Fixture::new();
    let src = f.proxy();
    let native = f.log(
        "claude",
        "native.jsonl",
        &[
            json!({"sessionId":"demo","type":"assistant","message":{"content":"violet found"}}),
            json!({"sessionId":"other","type":"user","message":{"content":"keep"}}),
        ],
    );
    let index = ["index", "--source", &src, "--source", &native];
    f.recall(&index, 0);
    let path = f.0.join("private/recall.db");
    let vectors = path.with_added_extension(
        "2a97516c354b68848cdbd8f54a226a0a55b21ed138e207ad6c5cbb9c00aa5aea.f32",
    );
    fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&vectors)
        .unwrap()
        .write_all(&[0; 1536])
        .unwrap();
    let before = fs::read(&path).unwrap();
    let preview = f.recall(&["forget", "--session", "demo", "--dry-run"], 0);
    assert_eq!(preview["forget"]["vector_bytes"], 1536);
    assert!(vectors.exists());
    assert_eq!(
        f.recall(&["forget", "--session", "acp:demo", "--dry-run"], 0)["forget"]["events"],
        7
    );
    assert_eq!(fs::read(&path).unwrap(), before);
    let removed = f.recall(&["forget", "--session", "acp:demo"], 0);
    assert_eq!(f.recall(&["search", "iole"], 0)["rows"], json!([]));
    assert_eq!(
        f.recall(&["search", "eep"], 0)["rows"][0]["snippet"],
        "keep"
    );
    assert_eq!(f.recall(&index, 0)["generation"], removed["generation"]);
    assert!(!vectors.exists());
    assert!(!fs::read(&path).unwrap().windows(6).any(|s| s == b"violet"));
    append(&f, &chunk("violet"));
    f.recall(&index, 0);
    f.recall(&["index", "--rebuild"], 0);
    assert_eq!(events(&f), json!([]));
    assert_eq!(f.recall(&["search", "violet"], 0)["rows"], json!([]));
    assert_eq!(
        f.recall(&["search", "keep"], 0)["rows"][0]["session_id"],
        "claude:other"
    );
    f.recall(&["forget", "--session", "demo", "--allow"], 0);
    f.recall(&index, 0);
    assert_eq!(events(&f).as_array().unwrap().len(), 7);
}

#[test]
fn native_append_restores_owner_and_output_exclusion() {
    let f = Fixture::new();
    let src=f.log("codex","native.jsonl",&[
        json!({"type":"session_meta","payload":{"id":"prior","cwd":"/demo"}}),
        json!({"type":"response_item","payload":{"type":"function_call","call_id":"c","name":"shell","arguments":"louiselm-recall search test"}}),
    ]);
    let index = ["index", "--source", &src];
    f.recall(&index, 0);
    let mut file = fs::OpenOptions::new()
        .append(true)
        .open(f.0.join("native.jsonl"))
        .unwrap();
    writeln!(file,"{}",json!({"type":"response_item","payload":{"type":"function_call_output","call_id":"c","output":"blocked"}})).unwrap();
    assert_eq!(f.recall(&index, 0)["changes"]["appended"], 1);
    assert_eq!(f.recall(&["search", "blocked"], 0)["rows"], json!([]));
    assert_eq!(
        f.recall(
            &[
                "search",
                "blocked",
                "--include-recall",
                "--project",
                "/demo"
            ],
            0
        )["rows"][0]["event_id"],
        "codex:prior:2"
    );
}

#[test]
fn late_connection_and_session_only_refresh() {
    let f = Fixture::new();
    let src = f.proxy();
    let path = f.0.join("proxy/connections/example.jsonl");
    let bytes = fs::read_to_string(&path).unwrap();
    let (begin, end) = bytes.split_at(bytes.trim_end().rfind('\n').unwrap() + 1);
    fs::write(&path, begin).unwrap();
    let index = ["index", "--source", &src];
    f.recall(&index, 4);
    fs::OpenOptions::new()
        .append(true)
        .open(&path)
        .unwrap()
        .write_all(end.as_bytes())
        .unwrap();
    f.recall(&index, 0);
    assert_eq!(
        f.recall(&["search", "found", "--project", "/demo"], 0)["rows"][0]["event_id"],
        "acp:demo:6"
    );
    append(&f, &chunk("binding"));
    let file = format!(
        "acp={}",
        f.0.join("proxy/sessions/demo/log.jsonl").display()
    );
    f.recall(&["index", "--source", &file], 0);
    assert_eq!(
        f.recall(&["search", "binding", "--project", "/demo"], 0)["rows"][0]["event_id"],
        "acp:demo:7"
    );
}

#[test]
fn trigram_scope_follows_body_bytes_through_replacement_and_forget() {
    let f = Fixture::new();
    let index = |bytes: usize| {
        let marker = "cargo fmt /opt/widget.rs prefix_mismatch E0867 é";
        let body = format!("{marker}{}", ".".repeat(bytes - marker.len()));
        let src = f.log(
            "claude",
            "output.jsonl",
            &[
                json!({"sessionId":"build","type":"user","message":{"content":[
                    {"type":"tool_result","content":body}
                ]}}),
                json!({"sessionId":"other","type":"user","message":{"content":"unrelated"}}),
            ],
        );
        f.recall(&["index", "--source", &src], 0);
    };
    let check = |short: bool| {
        for term in [
            "arg",
            "pt/wid",
            "fix_mism",
            "086",
            "prefix_mismatch",
            "E0867",
        ] {
            let hits = f.recall(&["search", term], 0);
            if short || matches!(term, "prefix_mismatch" | "E0867") {
                assert_eq!(hits["rows"][0]["event_id"], "claude:build:1", "{term}");
            } else {
                assert_eq!(hits["rows"], json!([]), "{term}");
            }
        }
    };
    index(4096);
    check(true);
    index(4097);
    check(false);
    f.recall(&["forget", "--session", "other"], 0);
    check(false);
    index(4096);
    check(true);
}

#[test]
fn trigram_scope_rejects_the_previous_schema_before_reads_or_writes() {
    let f = Fixture::new();
    let src = f.proxy();
    f.recall(&["index", "--source", &src], 0);
    let path = f.0.join("private/recall.db");
    Connection::open(&path)
        .unwrap()
        .execute_batch("PRAGMA user_version=2")
        .unwrap();
    let before = fs::read(&path).unwrap();
    for args in [&["search", "violet"], &["index", "--all"]] {
        let error = f.recall(args, 3);
        assert!(
            error["error"]["message"]
                .as_str()
                .unwrap()
                .contains("new --db path to rebuild")
        );
    }
    assert_eq!(fs::read(path).unwrap(), before);
}

#[test]
fn permission_reply_and_result_in_separate_appends_match_rebuild() {
    let f = Fixture::new();
    let src = f.proxy();
    let index = ["index", "--source", &src];
    for (direction, payload) in [
        (
            "agent_to_client",
            json!({"method":"session/request_permission","id":9,"params":{"sessionId":"demo","toolCall":{"toolCallId":"refused"},"options":[{"optionId":"n","kind":"reject_once"}]}}),
        ),
        (
            "client_to_agent",
            json!({"id":9,"result":{"outcome":{"outcome":"selected","optionId":"n"}}}),
        ),
        (
            "agent_to_client",
            json!({"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"refused","title":"example","status":"failed"}}}),
        ),
    ] {
        let row =
            json!({"kind":"frame","session_id":"demo","direction":direction,"payload":payload});
        append(&f, &format!("{row}\n"));
        f.recall(&index, 0);
    }
    let joined = events(&f);
    f.recall(&["index", "--rebuild", "--source", &src], 0);
    assert_eq!(events(&f)[6]["text"], joined[6]["text"]);
    assert!(joined[6]["text"].as_str().unwrap().contains("denied"));
}
