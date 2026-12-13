use axton_binding::actor;
use serde_json::{Value, json};
use std::time::{Duration, Instant};
fn wait(id: u64) -> Vec<Value> {
    let start = Instant::now();
    loop {
        let events = actor::drain(id);
        if !events.is_empty() {
            return events;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(2));
    }
}
fn open(path: &std::path::Path) -> u64 {
    open_schema(path, schema())
}
fn open_schema(path: &std::path::Path, schema: Value) -> u64 {
    static INIT: std::sync::Once = std::sync::Once::new();
    INIT.call_once(|| {
        axton_sqlite::SqliteStore::set_application_data_directory(
            std::env::temp_dir().join("axton-task5-locks"),
        )
        .unwrap()
    });
    actor::open(
        json!({"type":"open","requestId":"o","path":path,"stream":"User:u","schema":schema}),
        Box::new(|_| {}),
    )
    .unwrap()
}
#[test]
fn open_derives_durable_context_and_keeps_routing_id() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    let events = wait(id);
    assert_eq!(events[0]["ok"], true, "{events:?}");
    assert_eq!(
        events[0]["value"]["context"]["protocol"],
        axton_client::wire::PROTOCOL
    );
    assert!(events[0]["value"]["clientId"].is_string());
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}
#[test]
fn identical_queries_execute_independent_reads() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    for request in ["q1", "q2"] {
        actor::submit(id,json!({"type":"task","requestId":request,"command":{"kind":"invoke","name":"Lookup","version":1,"args":{},"store":false}})).unwrap();
    }
    let start = Instant::now();
    let mut reads = Vec::new();
    while reads.len() < 2 {
        for e in actor::drain(id) {
            if e["operation"]["route"] == "action" {
                let body: Value =
                    serde_json::from_str(e["operation"]["body"].as_str().unwrap()).unwrap();
                reads.push((e, body));
            }
        }
        assert!(start.elapsed() < Duration::from_secs(3), "{reads:?}");
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_ne!(reads[0].1["requestId"], reads[1].1["requestId"]);
    for (e, b) in reads {
        assert_eq!(b["protocol"], axton_client::wire::PROTOCOL);
        actor::submit(id,json!({"type":"effectResult","effectId":e["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"materialization":b["materialization"],"requestId":b["requestId"],"outcome":{"kind":"succeeded","result":[]},"records":[]})).unwrap()}})).unwrap();
    }
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

fn schema() -> Value {
    let mut s: Value =
        serde_json::from_str(include_str!("../../../fixtures/schemas/entry.json")).unwrap();
    s["actions"] = json!([{ "name":"Lookup", "version":1,"kind":"query","inputs":[],"outputs":[]}, {"name":"Write","version":1,"inputs":[{"kind":"model","name":"entry","model":"Entry","operation":"create","cardinality":"single"}],"outputs":[]}]);
    s
}
#[test]
fn handshake_reception_progresses_while_application_transaction_owns_worker() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let mut handshake = None;
    let start = Instant::now();
    while handshake.is_none() {
        for e in actor::drain(id) {
            if e["operation"]["route"] == "handshake" {
                handshake = Some(e)
            }
        }
        assert!(start.elapsed() < Duration::from_secs(2));
        std::thread::sleep(Duration::from_millis(2));
    }
    actor::submit(
        id,
        json!({"type":"task","requestId":"tx","command":{"kind":"transaction"}}),
    )
    .unwrap();
    let callback = wait(id)
        .into_iter()
        .find(|e| e["operation"]["kind"] == "callback")
        .unwrap();
    let h = handshake.unwrap();
    let body: Value = serde_json::from_str(h["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":h["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&json!({"protocol":axton_client::wire::PROTOCOL,"storeId":body["storeId"],"stream":body["stream"],"head":0,"projectionGeneration":"1"})).unwrap()}})).unwrap();
    // A socket effect is emitted by control before SQLite initialization can run.
    let events = wait(id);
    assert!(
        events.iter().any(|e| e["operation"]["kind"] == "socket"),
        "{events:?}"
    );
    actor::submit(id,json!({"type":"callbackResult","effectId":callback["effectId"],"transactionId":callback["operation"]["transactionId"],"ok":true})).unwrap();
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}
#[test]
fn no_store_returns_own_snapshot_and_duplicate_effect_completes_once() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"q","command":{"kind":"invoke","name":"Lookup","version":1,"args":{},"store":false}})).unwrap();
    let e = wait(id)
        .into_iter()
        .find(|e| e["operation"]["route"] == "action")
        .unwrap();
    let b: Value = serde_json::from_str(e["operation"]["body"].as_str().unwrap()).unwrap();
    let response = json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"materialization":b["materialization"],"requestId":b["requestId"],"outcome":{"kind":"succeeded","result":[{"id":"e","text":"snapshot","note":null}]},"records":[{"key":{"model":"Entry","identity":{"id":"e"}},"cursor":null,"state":{"text":"snapshot","note":null}}]});
    let answer = json!({"type":"effectResult","effectId":e["effectId"],"outcome":{"ok":true,"value":response.to_string()}});
    actor::submit(id, answer.clone()).unwrap();
    actor::submit(id, answer).unwrap();
    let events = wait(id);
    let completed: Vec<_> = events.iter().filter(|e| e["requestId"] == "q").collect();
    assert_eq!(completed.len(), 1, "{events:?}");
    assert_eq!(
        completed[0]["value"]["outcome"]["result"][0]["text"],
        "snapshot"
    );
    actor::submit(id,json!({"type":"task","requestId":"read","command":{"kind":"read","key":{"model":"Entry","identity":{"id":"e"}}}})).unwrap();
    let events = wait(id);
    assert_eq!(
        events.iter().find(|e| e["requestId"] == "read").unwrap()["value"],
        Value::Null
    );
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}
#[test]
fn real_slow_sql_keeps_fragment_reception_and_close_nonblocking() {
    use axton_client::{ClientStore, wire};
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    let id = open(&path);
    let opened = wait(id);
    assert_eq!(opened[0]["ok"], true);
    let context: wire::RequestContext =
        serde_json::from_value(opened[0]["value"]["context"].clone()).unwrap();
    let mut blocker = axton_sqlite::SqliteStore::open(&path).unwrap();
    blocker.begin().unwrap();
    blocker
        .execute("UPDATE axton_store SET start_cursor=start_cursor", &[])
        .unwrap();
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let start = Instant::now();
    let h = loop {
        let events = actor::drain(id);
        if let Some(h) = events
            .into_iter()
            .find(|e| e["operation"]["route"] == "handshake")
        {
            break h;
        }
        assert!(start.elapsed() < Duration::from_secs(2));
        std::thread::sleep(Duration::from_millis(2));
    };
    let body: Value = serde_json::from_str(h["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":h["effectId"],"outcome":{"ok":true,"value":json!({"protocol":axton_client::wire::PROTOCOL,"storeId":body["storeId"],"stream":"User:u","head":0,"projectionGeneration":"1"}).to_string()}})).unwrap();
    let socket = wait(id)
        .into_iter()
        .find(|e| e["operation"]["kind"] == "socket")
        .unwrap();
    let changes = ["a", "b"]
        .into_iter()
        .map(|id| wire::AuthorityChange::Record {
            key: wire::RecordKey {
                model: "Entry".into(),
                identity: json!({"id":id}),
            },
            cursor: 1,
            state: json!({"text":id,"note":null}),
        })
        .collect();
    let plan = wire::freeze_delivery(
        context,
        "socket-plan".into(),
        wire::DeliveryPurpose::Sync,
        0,
        1,
        1,
        8_000_000_000_000_000,
        vec![wire::DeliveryUnit {
            index: 0,
            through: Some(1),
            changes,
        }],
        1,
    )
    .unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":socket["effectId"],"outcome":{"ok":true,"value":{"event":"message","body":json!({"header":plan.header,"parts":[plan.parts[0].clone()]}).to_string()}}})).unwrap();
    let events = wait(id);
    assert!(
        events.iter().any(|e| e["operation"]["kind"] == "timer"),
        "control did not admit the fragment while SQL writer was blocked: {events:?}"
    );
    assert!(
        events.iter().all(|e| e["operation"]["route"] != "pull"),
        "a fragment must not request an old persisted server response"
    );
    actor::submit(id,json!({"type":"effectResult","effectId":socket["effectId"],"outcome":{"ok":true,"value":{"event":"message","body":json!({"header":plan.header,"parts":[plan.parts[1].clone()]}).to_string()}}})).unwrap();
    let mut invalid = plan.parts[1].clone();
    invalid.changes[0] = wire::AuthorityChange::Remove {
        key: invalid.changes[0].key().clone(),
        cursor: 1,
    };
    actor::submit(id,json!({"type":"effectResult","effectId":socket["effectId"],"outcome":{"ok":true,"value":{"event":"message","body":json!({"header":plan.header,"parts":[invalid]}).to_string()}}})).unwrap();
    let events = wait(id);
    assert!(
        events.iter().any(|e| e["diagnostic"]["message"]
            .as_str()
            .is_some_and(|message| message.contains("fragment correlation mismatch"))),
        "control did not validate the next frame while SQL was blocked: {events:?}"
    );
    assert_eq!(
        blocker
            .query("SELECT start_cursor FROM axton_store", &[])
            .unwrap()
            .rows[0][0],
        Value::Null
    );
    let close = Instant::now();
    actor::detach(id);
    assert!(close.elapsed() < Duration::from_millis(200));
    blocker.rollback().unwrap();
    drop(blocker);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}
#[test]
fn mutation_local_acceptance_precedes_backend_settlement_and_survives_reopen() {
    use axton_client::wire;
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    let id = open(&path);
    let opened = wait(id);
    assert_eq!(opened[0]["ok"], true);
    actor::submit(id,json!({"type":"task","requestId":"submit","command":{"kind":"submitAction","name":"Write","version":1,"args":{"entry":{"id":"e","text":"local","note":null}}}})).unwrap();
    let local = wait(id);
    let completion = local.iter().find(|e| e["requestId"] == "submit").unwrap();
    assert_eq!(completion["ok"], true, "{local:?}");
    let call = completion["value"]["callId"].clone();
    assert!(local.iter().all(|e| e["type"] != "callCompleted"));
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let mut completed = Vec::new();
    let start = Instant::now();
    while completed.is_empty() {
        for e in actor::drain(id) {
            if e["type"] == "callCompleted" {
                completed.push(e);
                continue;
            }
            let Some(body) = e["operation"]["body"].as_str() else {
                continue;
            };
            let b: Value = serde_json::from_str(body).unwrap();
            let response = match e["operation"]["route"].as_str() {
                Some("handshake") => {
                    json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"head":0,"projectionGeneration":"1"})
                }
                Some("push") => {
                    let request: wire::MutationRequest = serde_json::from_value(b).unwrap();
                    json!(wire::BatchAcknowledgement {
                        context: request.context.clone(),
                        batch_id: request.batch_id,
                        digest: request.digest,
                        results: vec![wire::MutationResult {
                            mutation_id: request.mutations[0].id,
                            outcome: wire::MutationOutcome::Accepted {
                                sync_cursor: 0,
                                materialization: request.context.materialization,
                                result: Value::Null,
                                targets: vec![wire::SettlementTarget::Private {
                                    record: wire::ReadRecord {
                                        key: wire::RecordKey {
                                            model: "Entry".into(),
                                            identity: json!({"id":"e"})
                                        },
                                        cursor: (),
                                        state: json!({"text":"server","note":null})
                                    }
                                }]
                            }
                        }]
                    })
                }
                Some("pull") => {
                    let request: wire::DeltaRequest = serde_json::from_value(b).unwrap();
                    let p = wire::freeze_delivery(
                        request.context,
                        "empty".into(),
                        wire::DeliveryPurpose::Bootstrap,
                        0,
                        0,
                        0,
                        8_000_000_000_000_000,
                        vec![wire::DeliveryUnit {
                            index: 0,
                            through: Some(0),
                            changes: vec![],
                        }],
                        1,
                    )
                    .unwrap();
                    json!({"header":p.header,"parts":p.parts})
                }
                _ => continue,
            };
            actor::submit(id,json!({"type":"effectResult","effectId":e["effectId"],"outcome":{"ok":true,"value":response.to_string()}})).unwrap();
        }
        assert!(start.elapsed() < Duration::from_secs(5), "no settled Call");
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(completed.len(), 1);
    assert_eq!(completed[0]["callId"], call);
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
    let id = open(&path);
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(id,json!({"type":"task","requestId":"outcome","command":{"kind":"callCompletion","callId":call}})).unwrap();
    let persisted = wait(id);
    assert_eq!(
        persisted
            .iter()
            .find(|e| e["requestId"] == "outcome")
            .unwrap()["ok"],
        true
    );
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}
#[test]
fn sync_and_direct_401_share_one_refresh_and_retry_original_requests() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(id,json!({"type":"task","requestId":"connect","command":{"kind":"connect","refreshAuth":true}})).unwrap();
    let start = Instant::now();
    let handshake = loop {
        if let Some(e) = actor::drain(id)
            .into_iter()
            .find(|e| e["operation"]["route"] == "handshake")
        {
            break e;
        }
        assert!(start.elapsed() < Duration::from_secs(3));
        std::thread::sleep(Duration::from_millis(2));
    };
    actor::submit(id,json!({"type":"task","requestId":"q","command":{"kind":"invoke","name":"Lookup","version":1,"args":{},"store":false}})).unwrap();
    let direct = wait(id)
        .into_iter()
        .find(|e| e["operation"]["route"] == "action")
        .unwrap();
    for e in [&handshake, &direct] {
        actor::submit(id,json!({"type":"effectResult","effectId":e["effectId"],"outcome":{"ok":false,"error":{"message":"expired credential","status":401}}})).unwrap();
    }
    let mut refreshes = Vec::new();
    for _ in 0..30 {
        refreshes.extend(
            actor::drain(id)
                .into_iter()
                .filter(|e| e["operation"]["kind"] == "refreshAuth"),
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(refreshes.len(), 1);
    actor::submit(id,json!({"type":"effectResult","effectId":refreshes[0]["effectId"],"outcome":{"ok":true,"value":null}})).unwrap();
    let start = Instant::now();
    let mut retried = Vec::new();
    while retried.len() < 2 {
        retried.extend(actor::drain(id).into_iter().filter(|e| {
            matches!(
                e["operation"]["route"].as_str(),
                Some("handshake" | "action")
            )
        }));
        assert!(start.elapsed() < Duration::from_secs(3), "{retried:?}");
        std::thread::sleep(Duration::from_millis(2));
    }
    for original in [handshake, direct] {
        let route = original["operation"]["route"].clone();
        assert_eq!(
            retried
                .iter()
                .find(|e| e["operation"]["route"] == route)
                .unwrap()["operation"]["body"],
            original["operation"]["body"]
        );
    }
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}
#[test]
fn storing_reads_wait_for_initial_s_commit_but_no_store_does_not() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let start = Instant::now();
    let handshake = loop {
        if let Some(e) = actor::drain(id)
            .into_iter()
            .find(|e| e["operation"]["route"] == "handshake")
        {
            break e;
        }
        assert!(start.elapsed() < Duration::from_secs(3));
        std::thread::sleep(Duration::from_millis(2));
    };
    for (request, store) in [("stored", true), ("unstored", false)] {
        actor::submit(id,json!({"type":"task","requestId":request,"command":{"kind":"invoke","name":"Lookup","version":1,"args":{},"store":store}})).unwrap();
    }
    let mut reads = Vec::new();
    for _ in 0..30 {
        reads.extend(
            actor::drain(id)
                .into_iter()
                .filter(|e| e["operation"]["route"] == "action"),
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(reads.len(), 1, "storetrue escaped before S commit");
    let b: Value = serde_json::from_str(reads[0]["operation"]["body"].as_str().unwrap()).unwrap();
    assert_eq!(b["store"], false);
    let b: Value = serde_json::from_str(handshake["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":handshake["effectId"],"outcome":{"ok":true,"value":json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"head":7,"projectionGeneration":"1"}).to_string()}})).unwrap();
    let start = Instant::now();
    let read = loop {
        if let Some(e) = actor::drain(id)
            .into_iter()
            .find(|e| e["operation"]["route"] == "action")
        {
            break e;
        }
        assert!(start.elapsed() < Duration::from_secs(3));
        std::thread::sleep(Duration::from_millis(2));
    };
    let b: Value = serde_json::from_str(read["operation"]["body"].as_str().unwrap()).unwrap();
    assert_eq!(b["store"], true);
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}
#[test]
fn provisional_mutation_rolls_back_and_watch_never_publishes_optimism_before_commit() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(
        id,
        json!({"type":"task","requestId":"watch","command":{"kind":"watch","model":"Entry"}}),
    )
    .unwrap();
    let _ = wait(id);
    actor::submit(
        id,
        json!({"type":"task","requestId":"tx","command":{"kind":"transaction"}}),
    )
    .unwrap();
    let callback = wait(id)
        .into_iter()
        .find(|e| e["operation"]["kind"] == "callback")
        .unwrap();
    actor::submit(id,json!({"type":"transactionCommand","requestId":"local","transactionId":callback["operation"]["transactionId"],"command":{"kind":"submitMutation","name":"Write","version":1,"args":{"entry":{"id":"e","text":"provisional","note":null}}}})).unwrap();
    let local = wait(id);
    assert!(local.iter().all(|e| e["type"] != "observerChanged"));
    let call = local.iter().find(|e| e["requestId"] == "local").unwrap()["value"]["callId"].clone();
    assert!(call.is_string());
    actor::submit(id,json!({"type":"callbackResult","effectId":callback["effectId"],"transactionId":callback["operation"]["transactionId"],"ok":false,"error":"application rollback"})).unwrap();
    let events = wait(id);
    assert!(
        events.iter().any(|e| e["type"] == "transactionCallState"
            && e["callId"] == call
            && e["state"] == "rolledBack"),
        "{events:?}"
    );
    assert!(events.iter().all(|e| e["type"] != "observerChanged"));
    actor::submit(
        id,
        json!({"type":"task","requestId":"status","command":{"kind":"status"}}),
    )
    .unwrap();
    let events = wait(id);
    let status = events.iter().find(|e| e["requestId"] == "status").unwrap();
    assert_eq!(status["ok"], true, "{events:?}");
    assert_eq!(status["value"]["pending"], 0);
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn handshake_generation_change_upgrades_before_the_first_stored_read() {
    use axton_client::wire;
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    let id = open(&path);
    let opened = wait(id);
    assert_eq!(opened[0]["ok"], true);
    let old: wire::RequestContext =
        serde_json::from_value(opened[0]["value"]["context"].clone()).unwrap();
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let events = wait(id);
    let handshake = events
        .iter()
        .find(|e| e["operation"]["route"] == "handshake")
        .unwrap();
    actor::submit(id,json!({"type":"task","requestId":"query","command":{"kind":"invoke","name":"Lookup","version":1,"args":{}}})).unwrap();
    std::thread::sleep(Duration::from_millis(30));
    assert!(
        actor::drain(id)
            .iter()
            .all(|e| e["operation"]["route"] != "action")
    );
    actor::submit(id,json!({"type":"effectResult","effectId":handshake["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&wire::HandshakeResponse{protocol:axton_client::wire::PROTOCOL,store_id:old.store_id.clone(),stream:old.stream.clone(),head:0,projection_generation:"2".into()}).unwrap()}})).unwrap();
    let start = Instant::now();
    let read = loop {
        let events = actor::drain(id);
        // The only HTTP effects are the five Stream-era routes.
        assert!(
            events.iter().all(|e| e["operation"]["kind"] != "http"
                || ["handshake", "push", "pull", "action", "fetch"]
                    .contains(&e["operation"]["route"].as_str().unwrap_or(""))),
            "{events:?}"
        );
        if let Some(e) = events
            .into_iter()
            .find(|e| e["operation"]["route"] == "action")
        {
            break e;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(2));
    };
    let body: Value = serde_json::from_str(read["operation"]["body"].as_str().unwrap()).unwrap();
    // The backend reported generation 2. The upgrade committed with the
    // handshake, so the parked read runs in the new context.
    assert_ne!(body["materialization"], json!(old.materialization));
    assert_eq!(body["invocation"]["name"], "Lookup");
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

fn until_effect(id: u64, found: impl Fn(&Value) -> bool) -> Value {
    let start = Instant::now();
    loop {
        if let Some(e) = actor::drain(id).into_iter().find(|e| found(e)) {
            return e;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(2));
    }
}
#[test]
fn a_query_in_flight_across_an_upgrade_returns_its_result_and_installs_nothing() {
    use axton_client::wire;
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    let opened = wait(id);
    let old: wire::RequestContext =
        serde_json::from_value(opened[0]["value"]["context"].clone()).unwrap();
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let handshake = until_effect(id, |e| e["operation"]["route"] == "handshake");
    let answer = |generation: &str| {
        serde_json::to_string(&wire::HandshakeResponse {
            protocol: wire::PROTOCOL,
            store_id: old.store_id.clone(),
            stream: old.stream.clone(),
            head: 0,
            projection_generation: generation.into(),
        })
        .unwrap()
    };
    actor::submit(id,json!({"type":"effectResult","effectId":handshake["effectId"],"outcome":{"ok":true,"value":answer("1")}})).unwrap();
    let socket = until_effect(id, |e| e["operation"]["kind"] == "socket");
    actor::submit(id,json!({"type":"task","requestId":"query","command":{"kind":"invoke","name":"Lookup","version":1,"args":{}}})).unwrap();
    let read = until_effect(id, |e| e["operation"]["route"] == "action");
    let body: Value = serde_json::from_str(read["operation"]["body"].as_str().unwrap()).unwrap();
    assert_eq!(body["materialization"], json!(old.materialization));
    // The socket handshake reports generation 2 while the read is in flight.
    actor::submit(id,json!({"type":"effectResult","effectId":socket["effectId"],"outcome":{"ok":true,"value":{"event":"message","body":answer("2")}}})).unwrap();
    let start = Instant::now();
    loop {
        actor::submit(
            id,
            json!({"type":"task","requestId":"status","command":{"kind":"status"}}),
        )
        .unwrap();
        let status = until_effect(id, |e| e["requestId"] == "status");
        if status["value"]["context"]["materialization"] != json!(old.materialization) {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
    }
    let response = json!({"protocol":wire::PROTOCOL,"storeId":body["storeId"],"stream":body["stream"],"materialization":body["materialization"],"requestId":body["requestId"],"outcome":{"kind":"succeeded","result":["found"]},"records":[{"key":{"model":"Entry","identity":{"id":"q"}},"cursor":null,"state":{"text":"old contract","note":null}}]});
    actor::submit(id,json!({"type":"effectResult","effectId":read["effectId"],"outcome":{"ok":true,"value":response.to_string()}})).unwrap();
    let done = until_effect(id, |e| e["requestId"] == "query");
    assert_eq!(done["ok"], true, "{done}");
    assert_eq!(done["value"]["outcome"]["result"], json!(["found"]));
    actor::submit(id,json!({"type":"task","requestId":"read","command":{"kind":"read","key":{"model":"Entry","identity":{"id":"q"}}}})).unwrap();
    let row = until_effect(id, |e| e["requestId"] == "read");
    assert_eq!(row["ok"], true, "{row}");
    assert_eq!(
        row["value"],
        Value::Null,
        "a read of the previous context installed"
    );
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn runtime_closed_event_releases_exclusive_store_before_immediate_reopen() {
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    // Establish the process's test lock directory before the custom wake sink.
    let first = open(&path);
    assert_eq!(wait(first)[0]["ok"], true);
    actor::detach(first);
    assert!(actor::wait_closed(first, Duration::from_secs(5)));
    for _ in 0..32 {
        let (sent, received) = std::sync::mpsc::channel();
        let reopen = path.clone();
        let id = actor::open(
            json!({"type":"open","requestId":"o","path":path,"stream":"User:u","schema":schema()}),
            Box::new(move |id| {
                for event in actor::drain(id) {
                    if event["type"] == "runtimeClosed" {
                        let result = axton_sqlite::SqliteStore::open_exclusive(&reopen, "User:u")
                            .map(|_| ())
                            .map_err(|e| e.to_string());
                        sent.send(result).unwrap();
                    }
                }
            }),
        )
        .unwrap();
        actor::submit(id, json!({"type":"close"})).unwrap();
        assert_eq!(
            received.recv_timeout(Duration::from_secs(5)).unwrap(),
            Ok(())
        );
        actor::detach(id);
        assert!(actor::wait_closed(id, Duration::from_secs(5)));
    }
}

#[test]
fn refuses_pending_then_abandons_it_and_rotates_cloud_identity() {
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    let id = open(&path);
    let opened = wait(id);
    let old = opened[0]["value"]["context"].clone();
    actor::submit(id,json!({"type":"task","requestId":"mutation","command":{"kind":"submitAction","name":"Write","version":1,"args":{"entry":{"id":"a","text":"local","note":null}}}})).unwrap();
    let submitted = wait(id);
    let call = submitted
        .iter()
        .find(|e| e["requestId"] == "mutation")
        .unwrap()["value"]["callId"]
        .clone();
    actor::submit(
        id,
        json!({"type":"task","requestId":"refuse","command":{"kind":"resetStore"}}),
    )
    .unwrap();
    assert!(
        wait(id)
            .iter()
            .any(|e| e["requestId"] == "refuse" && e["ok"] == false)
    );
    actor::submit(id,json!({"type":"task","requestId":"reset","command":{"kind":"resetStore","discardPending":true}})).unwrap();
    let events = wait(id);
    assert!(
        events
            .iter()
            .any(|e| e["requestId"] == "reset" && e["ok"] == true),
        "{events:?}"
    );
    assert!(
        events.iter().any(|e| e["type"] == "callCompleted"
            && e["callId"] == call
            && e["outcome"]["code"] == "abandoned"),
        "{events:?}"
    );
    actor::submit(
        id,
        json!({"type":"task","requestId":"status","command":{"kind":"status"}}),
    )
    .unwrap();
    let events = wait(id);
    let status = &events.iter().find(|e| e["requestId"] == "status").unwrap()["value"];
    assert_ne!(status["context"]["storeId"], old["storeId"]);
    assert_eq!(status["pending"], 0);
    assert!(status["cursors"]["User:u"].is_null());
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
    let id = open(&path);
    assert_eq!(wait(id)[0]["ok"], true);
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn refused_query_uses_existing_bridge_status_outcome() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"query","command":{"kind":"invoke","name":"Lookup","version":1,"args":{},"store":false}})).unwrap();
    let events = wait(id);
    let effect = events
        .iter()
        .find(|e| e["operation"]["route"] == "action")
        .unwrap();
    let body: Value = serde_json::from_str(effect["operation"]["body"].as_str().unwrap()).unwrap();
    let response = json!({"protocol":axton_client::wire::PROTOCOL,"storeId":body["storeId"],"stream":body["stream"],"materialization":body["materialization"],"requestId":body["requestId"],"outcome":{"kind":"failed","code":"lookup.denied","message":"denied"},"records":[]});
    actor::submit(id,json!({"type":"effectResult","effectId":effect["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&response).unwrap()}})).unwrap();
    let events = wait(id);
    let completed = events.iter().find(|e| e["requestId"] == "query").unwrap();
    assert_eq!(completed["value"]["outcome"]["status"], "failed");
    assert_eq!(completed["value"]["outcome"]["execution"], "rejected");
    assert_eq!(completed["value"]["outcome"]["code"], "lookup.denied");
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn callback_held_reset_fences_pre_reset_handshake_initialization() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let h = wait(id)
        .into_iter()
        .find(|e| e["operation"]["route"] == "handshake")
        .unwrap();
    actor::submit(
        id,
        json!({"type":"task","requestId":"tx","command":{"kind":"transaction"}}),
    )
    .unwrap();
    let callback = wait(id)
        .into_iter()
        .find(|e| e["operation"]["kind"] == "callback")
        .unwrap();
    let request: Value = serde_json::from_str(h["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":h["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&json!({"protocol":axton_client::wire::PROTOCOL,"storeId":request["storeId"],"stream":request["stream"],"head":47,"projectionGeneration":"1"})).unwrap()}})).unwrap();
    assert!(wait(id).iter().any(|e| e["operation"]["kind"] == "socket"));
    actor::submit(id,json!({"type":"task","requestId":"reset","command":{"kind":"resetStore","discardPending":true}})).unwrap();
    actor::submit(id,json!({"type":"callbackResult","effectId":callback["effectId"],"transactionId":callback["operation"]["transactionId"],"ok":true})).unwrap();
    let start = Instant::now();
    loop {
        if actor::drain(id).iter().any(|e| e["requestId"] == "reset") {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(2));
    }
    actor::submit(
        id,
        json!({"type":"task","requestId":"status","command":{"kind":"status"}}),
    )
    .unwrap();
    // Reset can publish reconnect effects before the worker answers status.
    // Wait for this request's completion rather than the first nonempty drain.
    let start = Instant::now();
    let mut events = Vec::new();
    let completed = loop {
        events.extend(actor::drain(id));
        if let Some(event) = events.iter().find(|e| e["requestId"] == "status") {
            break event.clone();
        }
        assert!(start.elapsed() < Duration::from_secs(5), "{events:?}");
        std::thread::sleep(Duration::from_millis(2));
    };
    assert_eq!(completed["ok"], true, "{events:?}");
    let status = &completed["value"];
    assert!(status["cursors"]["User:u"].is_null(), "{events:?}");
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn record_status_and_query_completion_use_canonical_paths() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"status","command":{"kind":"recordStatus","key":{"model":"Entry","identity":{"id":"e"}}}})).unwrap();
    let events = wait(id);
    assert!(
        events
            .iter()
            .any(|e| e["requestId"] == "status" && e["ok"] == true),
        "{events:?}"
    );
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"q","command":{"kind":"invoke","name":"Lookup","version":1,"args":{},"store":false}})).unwrap();
    let e = wait(id)
        .into_iter()
        .find(|e| e["operation"]["route"] == "action")
        .unwrap();
    let b: Value = serde_json::from_str(e["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":e["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"materialization":b["materialization"],"requestId":b["requestId"],"outcome":{"kind":"succeeded","result":[]},"records":[]})).unwrap()}})).unwrap();
    let events = wait(id);
    assert_eq!(
        events
            .iter()
            .filter(|e| e["type"] == "callCompleted" && e["callId"] == b["requestId"])
            .count(),
        1,
        "{events:?}"
    );
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn fetch_preserves_unavailable_and_invalid_response_codes() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"offline","command":{"kind":"fetch","model":"Entry","version":1,"identity":{"id":"e"},"store":false}})).unwrap();
    let events = wait(id);
    let event = events.iter().find(|e| e["requestId"] == "offline").unwrap();
    assert_eq!(event["details"]["code"], "fetch.unavailable");
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"bad","command":{"kind":"fetch","model":"Entry","version":1,"identity":{"id":"e"},"store":false}})).unwrap();
    let e = wait(id)
        .into_iter()
        .find(|e| e["operation"]["route"] == "fetch")
        .unwrap();
    let b: Value = serde_json::from_str(e["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":e["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"materialization":b["materialization"],"requestId":b["requestId"],"outcome":{"kind":"succeeded","result":{"id":"e"}},"records":[{"key":{"model":"Entry","identity":{"id":"e"}},"cursor":null,"state":{}}]})).unwrap()}})).unwrap();
    let events = wait(id);
    let event = events.iter().find(|e| e["requestId"] == "bad").unwrap();
    assert_eq!(event["details"]["code"], "fetch.invalid_response");
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn definitive_admission_refusal_retires_handle_before_reconnect() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let mut h = None;
    while h.is_none() {
        h = wait(id)
            .into_iter()
            .find(|e| e["operation"]["route"] == "handshake");
    }
    actor::submit(id,json!({"type":"effectResult","effectId":h.unwrap()["effectId"],"outcome":{"ok":false,"error":{"message":"upgrade","status":426,"refusal":"{\"minimumBuild\":7}"}}})).unwrap();
    let mut refused = false;
    while !refused {
        refused = wait(id)
            .iter()
            .any(|e| e["diagnostic"]["kind"] == "refused");
    }
    actor::submit(
        id,
        json!({"type":"task","requestId":"reconnect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let mut complete = None;
    while complete.is_none() {
        complete = wait(id).into_iter().find(|e| e["requestId"] == "reconnect");
    }
    assert_eq!(complete.unwrap()["ok"], true);
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn nonexistent_bound_registration_has_structured_closed_failure() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"missing","command":{"kind":"streamBootstrap","stream":"User:u","subscriptionId":99}})).unwrap();
    let e = wait(id)
        .into_iter()
        .find(|e| e["requestId"] == "missing")
        .unwrap();
    assert_eq!(e["details"]["code"], "subscription.closed", "{e}");
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn raw_stream_seams_refuse_and_pause_resume_has_no_load_lane() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    for (request, command) in [
        (
            "stream",
            json!({"kind":"stream","stream":"User:u","subscribed":true}),
        ),
        (
            "unsubscribe",
            json!({"kind":"streamUnsubscribe","stream":"User:u","subscriptionId":1}),
        ),
    ] {
        actor::submit(
            id,
            json!({"type":"task","requestId":request,"command":command}),
        )
        .unwrap();
        let e = wait(id)
            .into_iter()
            .find(|e| e["requestId"] == request)
            .unwrap();
        assert_eq!(e["ok"], false);
        assert!(!e["error"].as_str().unwrap().contains("sqlite"), "{e}");
    }
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    for event in ["pause", "resume"] {
        actor::submit(
            id,
            json!({"type":"task","requestId":event,"command":{"kind":"connection","event":event}}),
        )
        .unwrap();
        let events = wait(id);
        assert!(
            !events.iter().any(|e| e["diagnostic"]["message"]
                .as_str()
                .is_some_and(|s| s.contains("load scheduling"))),
            "{events:?}"
        );
    }
    std::thread::sleep(Duration::from_millis(50));
    let events = actor::drain(id);
    assert!(
        !events.iter().any(|e| e["diagnostic"]["message"]
            .as_str()
            .is_some_and(|s| s.contains("load scheduling"))),
        "{events:?}"
    );
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn fetch_wrong_version_and_invalid_store_refuse_before_network() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    for (request, command) in [
        (
            "version",
            json!({"kind":"fetch","model":"Entry","version":99,"identity":{"id":"e"},"store":false}),
        ),
        (
            "store",
            json!({"kind":"fetch","model":"Entry","version":1,"identity":{"id":"e"},"store":{"Entry":false}}),
        ),
    ] {
        actor::submit(
            id,
            json!({"type":"task","requestId":request,"command":command}),
        )
        .unwrap();
        let events = wait(id);
        let e = events.iter().find(|e| e["requestId"] == request).unwrap();
        assert_eq!(e["details"]["code"], "fetch.invalid_options", "{events:?}");
        assert!(!events.iter().any(|e| e["operation"]["route"] == "fetch"));
    }
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn parked_first_s_fetch_stop_has_structured_unavailable() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"fetch","command":{"kind":"fetch","model":"Entry","version":1,"identity":{"id":"e"}}})).unwrap();
    actor::submit(
        id,
        json!({"type":"task","requestId":"stop","command":{"kind":"connection","event":"stop"}}),
    )
    .unwrap();
    let mut completed = None;
    while completed.is_none() {
        completed = wait(id).into_iter().find(|e| e["requestId"] == "fetch");
    }
    let e = completed.unwrap();
    assert_eq!(e["details"]["code"], "fetch.unavailable", "{e}");
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn fetch_snapshot_disagreement_keeps_store_failure_without_message_classification() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    wait(id);
    actor::submit(id,json!({"type":"task","requestId":"mismatch","command":{"kind":"fetch","model":"Entry","version":1,"identity":{"id":"e"},"store":false}})).unwrap();
    let effect = wait(id)
        .into_iter()
        .find(|e| e["operation"]["route"] == "fetch")
        .unwrap();
    let b: Value = serde_json::from_str(effect["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":effect["effectId"],"outcome":{"ok":true,"value":serde_json::to_string(&json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"materialization":b["materialization"],"requestId":b["requestId"],"outcome":{"kind":"succeeded","result":{"id":"e","text":"different","note":null}},"records":[{"key":{"model":"Entry","identity":{"id":"e"}},"cursor":null,"state":{"text":"canonical","note":null}}]})).unwrap()}})).unwrap();
    let event = wait(id)
        .into_iter()
        .find(|e| e["requestId"] == "mismatch")
        .unwrap();
    assert_eq!(event["details"]["code"], "fetch.store_failed", "{event}");
    assert!(
        event["details"]["message"]
            .as_str()
            .unwrap()
            .contains("differs from snapshot")
    );
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn failed_initial_status_closes_runtime_and_releases_store() {
    use axton_client::ClientStore;
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    let first = open(&path);
    assert_eq!(wait(first)[0]["ok"], true);
    actor::detach(first);
    assert!(actor::wait_closed(first, Duration::from_secs(5)));
    let mut store = axton_sqlite::SqliteStore::open(&path).unwrap();
    // Counters must pass admission first. The expired-progress cleanup then
    // corrupts the counter, reaching the worker's later initial status read.
    store.execute("INSERT INTO axton_delivery_progress(plan_id,digest,header,next_unit) VALUES('fault','fault','{\"expiresAt\":0}',0)", &[]).unwrap();
    store.execute_batch("CREATE TRIGGER startup_status_fault AFTER DELETE ON axton_delivery_progress BEGIN UPDATE axton_store SET next_mutation_id=-1; END").unwrap();
    drop(store);
    let id = open(&path);
    let mut events = wait(id);
    let failed = events
        .iter()
        .find(|event| event["requestId"] == "o")
        .unwrap();
    assert_eq!(failed["ok"], false, "{events:?}");
    assert!(
        failed["error"]
            .as_str()
            .unwrap()
            .contains("expected an unsigned integer"),
        "{events:?}"
    );
    let naturally_closed = actor::wait_closed(id, Duration::from_secs(1));
    events.extend(actor::drain(id));
    // The admitting open also refuses the corrupt counter; the lease is free
    // when that open fails for any reason but `store_in_use`.
    let lease_result = axton_sqlite::SqliteStore::open_exclusive(&path, "User:u")
        .map(|_| ())
        .map_err(|e| e.to_string());
    let lease_released = lease_result
        .as_ref()
        .err()
        .is_none_or(|e| !e.contains("store_in_use"));
    actor::detach(id);
    let detached_closed = actor::wait_closed(id, Duration::from_secs(1));
    assert!(
        naturally_closed,
        "failed startup stranded control: lease_released={lease_released}, lease_result={lease_result:?}, detached_closed={detached_closed}, events={events:?}"
    );
    assert!(detached_closed, "detach stranded failed startup");
    assert!(lease_released, "failed startup retained the Store lease");
    assert_eq!(
        events
            .iter()
            .filter(|event| event["type"] == "runtimeClosed")
            .count(),
        1,
        "{events:?}"
    );
}

#[test]
fn startup_failure_closes_runtime_and_releases_store() {
    use axton_client::ClientStore;
    // Open clears transient delivery staging, so only durable Store state
    // can fail startup.
    let fault = "UPDATE axton_store SET next_mutation_id=-1";
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    let first = open(&path);
    assert_eq!(wait(first)[0]["ok"], true);
    actor::detach(first);
    assert!(actor::wait_closed(first, Duration::from_secs(5)));
    let mut store = axton_sqlite::SqliteStore::open(&path).unwrap();
    store.execute_batch(fault).unwrap();
    drop(store);
    let id = open(&path);
    let mut events = wait(id);
    assert!(
        actor::wait_closed(id, Duration::from_secs(5)),
        "{fault}: {events:?}"
    );
    events.extend(actor::drain(id));
    assert_eq!(
        events
            .iter()
            .filter(|event| event["requestId"] == "o" && event["ok"] == false)
            .count(),
        1,
        "{fault}: {events:?}"
    );
    assert_eq!(
        events
            .iter()
            .filter(|event| event["type"] == "runtimeClosed")
            .count(),
        1,
        "{fault}: {events:?}"
    );
    // The admitting open refuses the corrupt counter; only `store_in_use`
    // would mean the failed startup kept the lease.
    let reopened = axton_sqlite::SqliteStore::open_exclusive(&path, "User:u");
    assert!(
        reopened
            .as_ref()
            .err()
            .is_none_or(|e| !e.to_string().contains("store_in_use")),
        "{fault}: retained lease"
    );
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(1)));
}

#[test]
fn accepted_create_settlement_wakes_lifecycle_dependent_update() {
    use axton_client::wire;
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("db");
    let mut schema = schema();
    schema["actions"].as_array_mut().unwrap().push(json!({"name":"Edit","version":1,"inputs":[{"kind":"model","name":"entry","model":"Entry","operation":"update","cardinality":"single","fields":["text"]}],"outputs":[]}));
    let id = open_schema(&path, schema);
    let opened = wait(id);
    assert_eq!(opened[0]["ok"], true);
    actor::submit(id,json!({"type":"task","requestId":"submit","command":{"kind":"submitAction","name":"Write","version":1,"args":{"entry":{"id":"e","text":"local","note":null}}}})).unwrap();
    let local = wait(id);
    let completion = local.iter().find(|e| e["requestId"] == "submit").unwrap();
    assert_eq!(completion["ok"], true, "{local:?}");
    let call = completion["value"]["callId"].clone();
    assert!(local.iter().all(|e| e["type"] != "callCompleted"));
    actor::submit(id,json!({"type":"task","requestId":"dependent","command":{"kind":"submitAction","name":"Edit","version":1,"args":{"entry":{"id":"e","text":"edited"}}}})).unwrap();
    assert_eq!(
        wait(id)
            .iter()
            .find(|e| e["requestId"] == "dependent")
            .unwrap()["ok"],
        true
    );
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let mut completed = Vec::new();
    let start = Instant::now();
    let mut batches = Vec::new();
    while completed.len() < 2 {
        for e in actor::drain(id) {
            if e["type"] == "callCompleted" {
                completed.push(e);
                continue;
            }
            let Some(body) = e["operation"]["body"].as_str() else {
                continue;
            };
            let b: Value = serde_json::from_str(body).unwrap();
            let response = match e["operation"]["route"].as_str() {
                Some("handshake") => {
                    json!({"protocol":axton_client::wire::PROTOCOL,"storeId":b["storeId"],"stream":b["stream"],"head":0,"projectionGeneration":"1"})
                }
                Some("push") => {
                    let request: wire::MutationRequest = serde_json::from_value(b).unwrap();
                    batches.push(request.batch_id);
                    assert_eq!(request.mutations.len(), 1);
                    json!(wire::BatchAcknowledgement {
                        context: request.context.clone(),
                        batch_id: request.batch_id,
                        digest: request.digest,
                        results: vec![wire::MutationResult {
                            mutation_id: request.mutations[0].id,
                            outcome: wire::MutationOutcome::Accepted {
                                sync_cursor: 0,
                                materialization: request.context.materialization,
                                result: Value::Null,
                                targets: vec![wire::SettlementTarget::Private {
                                    record: wire::ReadRecord {
                                        key: wire::RecordKey {
                                            model: "Entry".into(),
                                            identity: json!({"id":"e"})
                                        },
                                        cursor: (),
                                        state: json!({"text":"server","note":null})
                                    }
                                }]
                            }
                        }]
                    })
                }
                Some("pull") => {
                    let request: wire::DeltaRequest = serde_json::from_value(b).unwrap();
                    let p = wire::freeze_delivery(
                        request.context,
                        "empty".into(),
                        wire::DeliveryPurpose::Bootstrap,
                        0,
                        0,
                        0,
                        8_000_000_000_000_000,
                        vec![wire::DeliveryUnit {
                            index: 0,
                            through: Some(0),
                            changes: vec![],
                        }],
                        1,
                    )
                    .unwrap();
                    json!({"header":p.header,"parts":p.parts})
                }
                _ => continue,
            };
            actor::submit(id,json!({"type":"effectResult","effectId":e["effectId"],"outcome":{"ok":true,"value":response.to_string()}})).unwrap();
        }
        assert!(
            start.elapsed() < Duration::from_secs(5),
            "lifecycle dependent remained idle after accepted predecessor: {batches:?}"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(completed.len(), 2);
    assert_eq!(batches, vec![1, 2]);
    assert_eq!(completed[0]["callId"], call);
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn mutation_submitted_while_handshake_is_in_flight_pushes_after_it() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    assert_eq!(wait(id)[0]["ok"], true);
    actor::submit(
        id,
        json!({"type":"task","requestId":"connect","command":{"kind":"connect"}}),
    )
    .unwrap();
    let start = Instant::now();
    let handshake = loop {
        if let Some(e) = actor::drain(id)
            .into_iter()
            .find(|e| e["operation"]["route"] == "handshake")
        {
            break e;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(2));
    };
    actor::submit(id,json!({"type":"task","requestId":"submit","command":{"kind":"submitAction","name":"Write","version":1,"args":{"entry":{"id":"e","text":"local","note":null}}}})).unwrap();
    let start = Instant::now();
    let mut events = vec![];
    while !events.iter().any(|e: &Value| e["requestId"] == "submit") {
        events.extend(actor::drain(id));
        assert!(start.elapsed() < Duration::from_secs(5), "{events:?}");
        std::thread::sleep(Duration::from_millis(2));
    }
    std::thread::sleep(Duration::from_millis(30));
    assert!(
        actor::drain(id)
            .iter()
            .all(|e| e["operation"]["route"] != "push"),
        "no Batch freezes before the handshake sets S"
    );
    let body: Value =
        serde_json::from_str(handshake["operation"]["body"].as_str().unwrap()).unwrap();
    actor::submit(id,json!({"type":"effectResult","effectId":handshake["effectId"],"outcome":{"ok":true,"value":json!({"protocol":axton_client::wire::PROTOCOL,"storeId":body["storeId"],"stream":body["stream"],"head":3,"projectionGeneration":"1"}).to_string()}})).unwrap();
    let start = Instant::now();
    loop {
        if actor::drain(id)
            .iter()
            .any(|e| e["operation"]["route"] == "push")
        {
            break;
        }
        assert!(
            start.elapsed() < Duration::from_secs(5),
            "no push after handshake"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

/// Subscribe the bound Stream and park a `streamBootstrap` task as `request`.
fn park_bootstrap(id: u64, request: &str) {
    actor::submit(id, json!({"type":"task","requestId":format!("{request}-subscribe"),"command":{"kind":"streamSubscribe","stream":"User:u"}})).unwrap();
    let subscribed = until_effect(id, |e| e["requestId"] == format!("{request}-subscribe"));
    let subscription = subscribed["value"]["state"]["subscriptionId"].clone();
    actor::submit(id, json!({"type":"task","requestId":request,"command":{"kind":"streamBootstrap","stream":"User:u","subscriptionId":subscription}})).unwrap();
}

/// Connect, and answer the handshake with `error`.
fn refuse_handshake(id: u64, request: &str, error: Value) {
    actor::submit(
        id,
        json!({"type":"task","requestId":request,"command":{"kind":"connect"}}),
    )
    .unwrap();
    let handshake = until_effect(id, |e| e["operation"]["route"] == "handshake");
    actor::submit(id, json!({"type":"effectResult","effectId":handshake["effectId"],"outcome":{"ok":false,"error":error}})).unwrap();
}

#[test]
fn a_403_stops_the_connection_and_fails_bootstrap_until_reconnect() {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    wait(id);
    park_bootstrap(id, "first");
    refuse_handshake(
        id,
        "connect",
        json!({"message":"handshake failed: 403 {\"code\":\"store.binding\"}","status":403}),
    );
    let failed = until_effect(id, |e| e["requestId"] == "first");
    assert_eq!(failed["ok"], false, "{failed}");
    assert_eq!(failed["details"]["code"], "store.binding", "{failed}");
    // While the connection stays stopped, a new call fails at once.
    park_bootstrap(id, "second");
    let failed = until_effect(id, |e| e["requestId"] == "second");
    assert_eq!(failed["details"]["code"], "store.binding", "{failed}");
    // Connected again, it waits for the load once more.
    actor::submit(
        id,
        json!({"type":"task","requestId":"reconnect","command":{"kind":"connect"}}),
    )
    .unwrap();
    until_effect(id, |e| e["operation"]["route"] == "handshake");
    park_bootstrap(id, "third");
    let start = Instant::now();
    while start.elapsed() < Duration::from_millis(300) {
        assert!(
            !actor::drain(id).iter().any(|e| e["requestId"] == "third"),
            "a Bootstrap after reconnect waits"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    actor::detach(id);
    assert!(actor::wait_closed(id, Duration::from_secs(5)));
}

#[test]
fn an_admission_refusal_fails_bootstrap_with_its_body_code_or_connection_refused() {
    for (refusal, code) in [
        ("{\"code\":\"build.outdated\"}", "build.outdated"),
        ("{\"minimumBuild\":7}", "connection.refused"),
    ] {
        let d = tempfile::tempdir().unwrap();
        let id = open(&d.path().join("db"));
        wait(id);
        park_bootstrap(id, "waiting");
        refuse_handshake(
            id,
            "connect",
            json!({"message":"upgrade","status":426,"refusal":refusal}),
        );
        let failed = until_effect(id, |e| e["requestId"] == "waiting");
        assert_eq!(failed["details"]["code"], code, "{failed}");
        actor::detach(id);
        assert!(actor::wait_closed(id, Duration::from_secs(5)));
    }
}

#[test]
fn transient_failures_keep_bootstrap_waiting_without_a_refusal() {
    // A 403 whose code is not the server's binding or Stream refusal is the
    // application's own, and retried.
    for status in [401, 403, 404, 409, 410, 426, 500] {
        let d = tempfile::tempdir().unwrap();
        let id = open(&d.path().join("db"));
        wait(id);
        park_bootstrap(id, "waiting");
        refuse_handshake(
            id,
            "connect",
            json!({"message":format!("handshake failed: {status} {{\"code\":\"x\"}}"),"status":status}),
        );
        // It retries (a backoff timer or a refresh), reports no refusal, and the
        // Bootstrap keeps waiting.
        let start = Instant::now();
        let mut retried = false;
        while start.elapsed() < Duration::from_millis(300) {
            for e in actor::drain(id) {
                assert_ne!(e["requestId"], "waiting", "{status}: {e}");
                assert_ne!(e["diagnostic"]["kind"], "refused", "{status}: {e}");
                retried |=
                    e["operation"]["kind"] == "timer" || e["operation"]["kind"] == "refreshAuth";
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        assert!(retried, "{status}: retried");
        actor::detach(id);
        assert!(actor::wait_closed(id, Duration::from_secs(5)));
    }
}
