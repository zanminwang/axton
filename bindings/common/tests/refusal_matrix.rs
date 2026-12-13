//! Every way the server can refuse, wherever the refusal first comes back.
//!
//! Rows are failure answers, columns where the first one arrives. For every
//! cell the runtime must agree with `crates/client/src/sync/refusal.rs`:
//!
//! - a refusal (terminal) is reported exactly once, stops the connection, and
//!   every parked waiter - the Bootstrap, a read waiting for the Store's first
//!   commit, the refused call - and every later Bootstrap or direct call
//!   completes within [`BOUND`]; `bootstrap` fails with the refusal's code
//!   and the status shows it, a complete run too; after `connect` the same
//!   Store bootstraps, its queued Mutation settles, and no second report
//!   comes;
//! - any other failure is retried: no refusal is reported, and once the
//!   server answers, every waiter completes within [`BOUND`].
//!
//! Also pinned: two refusals arriving in one connection are reported once
//! ([`two_refusals_in_one_connection_are_reported_once`]); a refusal after a
//! `connect` recovery is reported again and fails its waiters again; a
//! refusal on a direct call stops every lane (no further request is sent);
//! an answer given as `{status, body}` is classified as the failure shape is
//! (the `shaped` rows).
//!
//! The fake server answers every effect itself: backoff timers at once, the
//! socket never (pulls carry the data), and the direct-call deadline never.
use axton_binding::actor;
use axton_client::wire;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

const BOUND: Duration = Duration::from_secs(5);
/// The direct-call deadline: its timer is the one the fake server never fires.
const DIRECT_TIMEOUT_MS: u64 = 600_000;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Column {
    /// The handshake that opens the connection, a Bootstrap parked.
    Handshake,
    /// The first pull, a Bootstrap parked.
    Pull,
    /// The Mutation batch, a Bootstrap parked (its pull held).
    Push,
    /// A Query, a Bootstrap and a storing read parked (the handshake held).
    Query,
    /// A Fetch, a Bootstrap and a storing read parked (the handshake held).
    Fetch,
    /// The Mutation batch after the Bootstrap completed.
    PushAfterBootstrap,
    /// A Query after the Bootstrap completed.
    QueryAfterBootstrap,
}
const COLUMNS: [Column; 7] = [
    Column::Handshake,
    Column::Pull,
    Column::Push,
    Column::Query,
    Column::Fetch,
    Column::PushAfterBootstrap,
    Column::QueryAfterBootstrap,
];
impl Column {
    fn route(self) -> &'static str {
        match self {
            Self::Handshake => "handshake",
            Self::Pull => "pull",
            Self::Push | Self::PushAfterBootstrap => "push",
            Self::Query | Self::QueryAfterBootstrap => "action",
            Self::Fetch => "fetch",
        }
    }
    fn after_bootstrap(self) -> bool {
        matches!(self, Self::PushAfterBootstrap | Self::QueryAfterBootstrap)
    }
    fn direct(self) -> bool {
        matches!(self, Self::Query | Self::Fetch | Self::QueryAfterBootstrap)
    }
    fn mutation(self) -> bool {
        matches!(self, Self::Push | Self::PushAfterBootstrap)
    }
}

struct Row {
    name: String,
    /// The failure the refused route answers, once.
    error: Value,
    /// The code `bootstrap` fails with, or `None` when it is retried.
    terminal: Option<&'static str>,
    /// How the application fails the credential refresh the failure asks
    /// for, once; `None` lets it succeed.
    refresh_error: Option<Value>,
    /// `error` is the `{status, body}` value of a successful effect, not a
    /// failed effect.
    shaped: bool,
}
fn row(name: impl Into<String>, error: Value, terminal: Option<&'static str>) -> Row {
    Row {
        name: name.into(),
        error,
        terminal,
        refresh_error: None,
        shaped: false,
    }
}
/// The same failure, answered as `{status, body}` (`body` the JSON text).
fn shaped(name: &str, status: u16, body: &str, terminal: Option<&'static str>) -> Row {
    Row {
        shaped: true,
        ..row(
            format!("{name}, {{status, body}}"),
            json!({"status":status,"body":body}),
            terminal,
        )
    }
}
fn rows() -> Vec<Row> {
    // The messages never say what the answer was: only `status`, `code` and
    // `refusal` decide.
    let admission =
        |status: u16, body: &str| json!({"message":"refused","status":status,"refusal":body});
    let coded = |status: u16, code: &str| json!({"message":"refused","status":status,"code":code});
    let mut rows = vec![
        row(
            "403 store.binding",
            coded(403, "store.binding"),
            Some("store.binding"),
        ),
        row(
            "403 stream.forbidden",
            coded(403, "stream.forbidden"),
            Some("stream.forbidden"),
        ),
        row(
            "426 protocol.unsupported",
            coded(426, "protocol.unsupported"),
            Some("protocol.unsupported"),
        ),
    ];
    for status in [401, 403, 426, 503] {
        rows.push(row(
            format!("admission refused {status}"),
            admission(status, "{\"code\":\"build.outdated\"}"),
            Some("build.outdated"),
        ));
    }
    rows.extend([
        row(
            "admission refused, no code",
            admission(426, "{\"minimumBuild\":7}"),
            Some("connection.refused"),
        ),
        row("app 403", coded(403, "client.owner_mismatch"), None),
        row(
            "proxy HTML 403",
            json!({"message":"handshake failed: 403 <html>Forbidden</html>","status":403}),
            None,
        ),
        row(
            "403 store.binding in the message only",
            json!({"message":"push failed: 403 {\"code\":\"store.binding\"}","status":403}),
            None,
        ),
        row(
            "401, refreshed",
            json!({"message":"authentication expired","status":401}),
            None,
        ),
        Row {
            refresh_error: Some(json!({"message":"credential refused"})),
            ..row(
                "401 after a refused refresh",
                json!({"message":"authentication expired","status":401}),
                None,
            )
        },
        // The refresh is the application's: even a failure shaped like the
        // server's binding refusal is not one.
        Row {
            refresh_error: Some(json!({"message":"refused","status":403,"code":"store.binding"})),
            ..row(
                "401, refresh failed 403 store.binding",
                json!({"message":"authentication expired","status":401}),
                None,
            )
        },
        row("404", coded(404, "route.missing"), None),
        row("409 context_mismatch", coded(409, "context_mismatch"), None),
        row("410", coded(410, "gone"), None),
        row("500", json!({"message":"internal","status":500}), None),
        row("no status", json!({"message":"connection reset"}), None),
        shaped(
            "403 store.binding",
            403,
            "{\"code\":\"store.binding\"}",
            Some("store.binding"),
        ),
        shaped(
            "403 stream.forbidden",
            403,
            "{\"code\":\"stream.forbidden\"}",
            Some("stream.forbidden"),
        ),
        shaped(
            "426 protocol.unsupported",
            426,
            "{\"code\":\"protocol.unsupported\"}",
            Some("protocol.unsupported"),
        ),
        shaped("app 403", 403, "{\"code\":\"client.owner_mismatch\"}", None),
        shaped("proxy HTML 403", 403, "<html>Forbidden</html>", None),
        shaped("403 without a code", 403, "{}", None),
        shaped("404", 404, "{\"code\":\"route.missing\"}", None),
        shaped(
            "409 context_mismatch",
            409,
            "{\"code\":\"context_mismatch\"}",
            None,
        ),
        shaped("500", 500, "internal", None),
    ]);
    rows
}

/// One runtime and the fake server answering it.
struct Server {
    id: u64,
    seen: Vec<Value>,
    refuse: Option<&'static str>,
    error: Value,
    refused: bool,
    refresh_error: Option<Value>,
    shaped: bool,
    hold: Vec<&'static str>,
    held: Vec<Value>,
    plans: u64,
}
impl Server {
    fn submit(&self, request: &str, command: Value) {
        actor::submit(
            self.id,
            json!({"type":"task","requestId":request,"command":command}),
        )
        .unwrap();
    }
    fn answer(&self, effect: &Value, outcome: Value) {
        actor::submit(
            self.id,
            json!({"type":"effectResult","effectId":effect["effectId"],"outcome":outcome}),
        )
        .unwrap();
    }
    fn pump(&mut self) {
        for event in actor::drain(self.id) {
            if let Some(operation) = event.get("operation").cloned() {
                self.effect(&event, &operation);
            }
            self.seen.push(event);
        }
    }
    fn effect(&mut self, event: &Value, operation: &Value) {
        match operation["kind"].as_str() {
            Some("timer") if operation["millis"] != DIRECT_TIMEOUT_MS => {
                self.answer(event, json!({"ok":true,"value":null}))
            }
            Some("refreshAuth") if self.refresh_error.is_some() => {
                let error = self.refresh_error.take();
                self.answer(event, json!({"ok":false,"error":error}))
            }
            Some("refreshAuth") => self.answer(event, json!({"ok":true,"value":null})),
            Some("http") => {
                let route = operation["route"].as_str().unwrap_or_default();
                if !self.refused && self.refuse == Some(route) {
                    self.refused = true;
                    self.refuse_with(event);
                } else if self.hold.contains(&route) {
                    self.held.push(event.clone());
                } else {
                    let response = self.response(route, operation);
                    self.answer(event, json!({"ok":true,"value":response.to_string()}));
                }
            }
            _ => {}
        }
    }
    /// Answer `event` with the row's failure, in its shape.
    fn refuse_with(&self, event: &Value) {
        let outcome = if self.shaped {
            json!({"ok":true,"value":self.error})
        } else {
            json!({"ok":false,"error":self.error})
        };
        self.answer(event, outcome);
    }
    /// The requests the runtime has sent so far.
    fn requests(&self) -> usize {
        self.seen
            .iter()
            .filter(|e| e["operation"]["kind"] == "http")
            .count()
    }
    /// What the server answers `route` when it does not refuse.
    fn response(&mut self, route: &str, operation: &Value) -> Value {
        let body: Value = serde_json::from_str(operation["body"].as_str().unwrap()).unwrap();
        let read = |result: Value, records: Value| json!({"protocol":wire::PROTOCOL,"storeId":body["storeId"],"stream":body["stream"],"materialization":body["materialization"],"requestId":body["requestId"],"outcome":{"kind":"succeeded","result":result},"records":records});
        match route {
            "handshake" => {
                json!({"protocol":wire::PROTOCOL,"storeId":body["storeId"],"stream":body["stream"],"head":0,"projectionGeneration":"1"})
            }
            "action" => read(json!([]), json!([])),
            "fetch" => read(
                json!({"id":"e","text":"t","note":null}),
                json!([{"key":{"model":"Entry","identity":{"id":"e"}},"cursor":null,"state":{"text":"t","note":null}}]),
            ),
            "pull" => {
                let request: wire::DeltaRequest = serde_json::from_value(body).unwrap();
                self.plans += 1;
                let plan = wire::freeze_delivery(
                    request.context,
                    format!("plan-{}", self.plans),
                    if request.bootstrap {
                        wire::DeliveryPurpose::Bootstrap
                    } else {
                        wire::DeliveryPurpose::Sync
                    },
                    request.after,
                    request.through,
                    request.through,
                    8_000_000_000_000_000,
                    vec![wire::DeliveryUnit {
                        index: 0,
                        through: Some(request.through),
                        changes: vec![],
                    }],
                    1,
                )
                .unwrap();
                json!({"header":plan.header,"parts":plan.parts})
            }
            "push" => {
                let request: wire::MutationRequest = serde_json::from_value(body).unwrap();
                json!(wire::BatchAcknowledgement {
                    context: request.context.clone(),
                    batch_id: request.batch_id,
                    digest: request.digest,
                    results: request
                        .mutations
                        .iter()
                        .map(|mutation| wire::MutationResult {
                            mutation_id: mutation.id,
                            outcome: wire::MutationOutcome::Accepted {
                                sync_cursor: 0,
                                materialization: request.context.materialization.clone(),
                                result: Value::Null,
                                targets: vec![wire::SettlementTarget::Private {
                                    record: wire::ReadRecord {
                                        key: wire::RecordKey {
                                            model: "Entry".into(),
                                            identity: json!({"id":"e"}),
                                        },
                                        cursor: (),
                                        state: json!({"text":"server","note":null}),
                                    },
                                }],
                            },
                        })
                        .collect(),
                })
            }
            other => panic!("unexpected route {other}"),
        }
    }
    /// Answer what was held, and hold nothing more.
    fn release(&mut self) {
        self.hold.clear();
        for event in std::mem::take(&mut self.held) {
            let operation = event["operation"].clone();
            let route = operation["route"].as_str().unwrap().to_string();
            let response = self.response(&route, &operation);
            self.answer(&event, json!({"ok":true,"value":response.to_string()}));
        }
    }
    /// Serve until `done` holds for what was seen, within [`BOUND`].
    fn until(&mut self, what: &str, done: impl Fn(&[Value]) -> bool) -> Result<(), String> {
        let start = Instant::now();
        loop {
            self.pump();
            if done(&self.seen) {
                return Ok(());
            }
            if start.elapsed() > BOUND {
                return Err(format!("{what}: still waiting after {BOUND:?}"));
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    /// Serve for `ms` with nothing to wait for.
    fn settle(&mut self, ms: u64) {
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(ms) {
            self.pump();
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    fn refusals(&self) -> usize {
        self.seen
            .iter()
            .filter(|e| e["diagnostic"]["kind"] == "refused")
            .count()
    }
}

fn completed<'a>(seen: &'a [Value], request: &str) -> Option<&'a Value> {
    seen.iter()
        .find(|e| e["type"] == "taskCompleted" && e["requestId"] == request)
}
fn completes(request: &'static str) -> impl Fn(&[Value]) -> bool {
    move |seen| completed(seen, request).is_some()
}
fn succeeds(request: &'static str) -> impl Fn(&[Value]) -> bool {
    move |seen| completed(seen, request).is_some_and(|e| e["ok"] == true)
}
fn fails_with(request: &'static str, code: &'static str) -> impl Fn(&[Value]) -> bool {
    move |seen| {
        completed(seen, request).is_some_and(|e| e["ok"] == false && e["details"]["code"] == code)
    }
}
fn bootstrap_phase(seen: &[Value], observer: &str) -> Option<Value> {
    seen.iter()
        .rev()
        .find(|e| e["type"] == "observerChanged" && e["observerId"] == observer)
        .map(|e| e["snapshot"]["status"]["bootstrap"].clone())
}
fn settled_call(seen: &[Value]) -> bool {
    seen.iter().any(|e| e["type"] == "callCompleted")
}

fn connect(server: &Server, request: &str) {
    server.submit(
        request,
        json!({"kind":"connect","refreshAuth":true,"directTimeoutMs":DIRECT_TIMEOUT_MS}),
    );
}
fn bootstrap(server: &Server, request: &str, subscription: &Value) {
    server.submit(
        request,
        json!({"kind":"streamBootstrap","stream":"User:u","subscriptionId":subscription}),
    );
}
fn direct(server: &Server, request: &str, column: Column, store: bool) {
    let command = if column == Column::Fetch {
        json!({"kind":"fetch","model":"Entry","version":1,"identity":{"id":"e"},"store":store})
    } else {
        json!({"kind":"invoke","name":"Lookup","version":1,"args":{},"store":store})
    };
    server.submit(request, command);
}
fn write(server: &Server) {
    server.submit(
        "write",
        json!({"kind":"submitAction","name":"Write","version":1,"args":{"entry":{"id":"e","text":"local","note":null}}}),
    );
}

fn cell(row: &Row, column: Column) -> Result<(), String> {
    let d = tempfile::tempdir().unwrap();
    let id = open(&d.path().join("db"));
    let mut s = Server {
        id,
        seen: vec![],
        refuse: None,
        error: row.error.clone(),
        refused: false,
        refresh_error: row.refresh_error.clone(),
        shaped: row.shaped,
        hold: vec![],
        held: vec![],
        plans: 0,
    };
    s.until("open", completes("o"))?;
    s.submit("sub", json!({"kind":"streamSubscribe","stream":"User:u"}));
    s.until("subscribe", succeeds("sub"))?;
    let subscribed = completed(&s.seen, "sub").unwrap()["value"].clone();
    let subscription = subscribed["state"]["subscriptionId"].clone();
    let observer = subscribed["observerId"].as_str().unwrap().to_string();

    // Park the waiters, then let the refused route answer.
    if column.after_bootstrap() {
        connect(&s, "connect");
        bootstrap(&s, "boot", &subscription);
        s.until("the first Bootstrap", succeeds("boot"))?;
        s.refuse = Some(column.route());
        if column.mutation() {
            write(&s);
        } else {
            direct(&s, "call", column, false);
        }
    } else {
        bootstrap(&s, "boot", &subscription);
        s.refuse = Some(column.route());
        match column {
            Column::Push => {
                s.hold = vec!["pull"];
                write(&s);
                s.until("the local write", succeeds("write"))?;
            }
            Column::Query | Column::Fetch => s.hold = vec!["handshake"],
            _ => {}
        }
        connect(&s, "connect");
        if column.direct() {
            let start = Instant::now();
            while s.held.is_empty() && start.elapsed() < BOUND {
                s.pump();
                std::thread::sleep(Duration::from_millis(1));
            }
            // Waits for the Store's first commit, then for the connection.
            direct(&s, "parked-read", column, true);
            direct(&s, "call", column, false);
        }
    }
    let start = Instant::now();
    while !s.refused {
        if start.elapsed() > BOUND {
            return Err(format!("the {} request was never sent", column.route()));
        }
        s.pump();
        std::thread::sleep(Duration::from_millis(1));
    }

    if let Some(code) = row.terminal {
        if !column.after_bootstrap() {
            s.until(
                "the parked Bootstrap fails with the refusal",
                fails_with("boot", code),
            )?;
        }
        if column.direct() {
            s.until("the refused call", completes("call"))?;
        }
        if matches!(column, Column::Query | Column::Fetch) {
            s.until(
                "the read parked for the first commit",
                completes("parked-read"),
            )?;
        }
        s.until("the status shows the refusal", |seen| {
            bootstrap_phase(seen, &observer)
                .is_some_and(|b| b["phase"] == "failed" && b["error"]["code"] == code)
        })?;
        bootstrap(&s, "boot-again", &subscription);
        s.until(
            "a later Bootstrap fails at once",
            fails_with("boot-again", code),
        )?;
        direct(&s, "later-call", Column::Query, false);
        s.until("a later Query", completes("later-call"))?;
        s.settle(50);
        if s.refusals() != 1 {
            return Err(format!("{} refusal reports", s.refusals()));
        }
        if column.mutation() && settled_call(&s.seen) {
            return Err("the refused Mutation settled".into());
        }
        // A direct call's refusal stopped every lane: what was held is
        // answered, and nothing more is sent.
        let sent = s.requests();
        s.refuse = None;
        s.release();
        s.settle(100);
        if s.requests() != sent {
            return Err(format!(
                "{} requests sent after the refusal",
                s.requests() - sent
            ));
        }
        // Recovery: connect again to a server that answers.
        connect(&s, "reconnect");
        bootstrap(&s, "boot-recovered", &subscription);
        s.until("the Bootstrap after connect", succeeds("boot-recovered"))?;
        s.until("the status after connect", |seen| {
            bootstrap_phase(seen, &observer).is_some_and(|b| b["phase"] == "complete")
        })?;
        if column.mutation() {
            s.until("the queued Mutation after connect", settled_call)?;
        }
        s.settle(20);
        if s.refusals() != 1 {
            return Err(format!("{} refusal reports after connect", s.refusals()));
        }
        // A refusal of the recovered connection is a new one: reported again,
        // and the waiters fail again.
        s.refuse = Some("action");
        s.refused = false;
        direct(&s, "second-call", Column::Query, false);
        s.until("the second refusal's call", completes("second-call"))?;
        s.until("the status shows the second refusal", |seen| {
            bootstrap_phase(seen, &observer)
                .is_some_and(|b| b["phase"] == "failed" && b["error"]["code"] == code)
        })?;
        bootstrap(&s, "boot-second", &subscription);
        s.until(
            "a Bootstrap after the second refusal fails at once",
            fails_with("boot-second", code),
        )?;
        s.settle(50);
        if s.refusals() != 2 {
            return Err(format!("{} refusal reports for two", s.refusals()));
        }
    } else {
        s.release();
        if !column.after_bootstrap() {
            s.until("the parked Bootstrap", succeeds("boot"))?;
        }
        if column.direct() {
            s.until("the failed call", completes("call"))?;
        }
        if matches!(column, Column::Query | Column::Fetch) {
            s.until(
                "the read parked for the first commit",
                succeeds("parked-read"),
            )?;
        }
        if column.mutation() {
            s.until("the retried Mutation", settled_call)?;
        }
        bootstrap(&s, "boot-again", &subscription);
        s.until("a later Bootstrap", succeeds("boot-again"))?;
        if s.refusals() != 0 {
            return Err(format!(
                "{} refusal reports for a retried failure",
                s.refusals()
            ));
        }
    }
    actor::detach(id);
    if !actor::wait_closed(id, BOUND) {
        return Err("close".into());
    }
    Ok(())
}

#[test]
fn every_refusal_wherever_it_arrives() {
    let rows = rows();
    let cells: Vec<(&Row, Column)> = rows
        .iter()
        .flat_map(|row| COLUMNS.iter().map(move |column| (row, *column)))
        .collect();
    let failures: Vec<String> = std::thread::scope(|scope| {
        cells
            .chunks(cells.len().div_ceil(8))
            .map(|chunk| {
                scope.spawn(move || {
                    chunk
                        .iter()
                        .filter_map(|(row, column)| {
                            cell(row, *column)
                                .err()
                                .map(|e| format!("{} x {column:?}: {e}", row.name))
                        })
                        .collect::<Vec<_>>()
                })
            })
            .collect::<Vec<_>>()
            .into_iter()
            .flat_map(|handle| handle.join().unwrap())
            .collect()
    });
    assert!(
        failures.is_empty(),
        "{} of {} cells failed:\n{}",
        failures.len(),
        cells.len(),
        failures.join("\n")
    );
}

/// Two refusals answered back to back in one connection (a Mutation's and a
/// direct call's, either first) are one report.
#[test]
fn two_refusals_in_one_connection_are_reported_once() {
    let rows = rows();
    let mut failures = vec![];
    for row in rows.iter().filter(|row| row.terminal.is_some()) {
        for direct_first in [true, false] {
            if let Err(e) = two_refusals(row, direct_first) {
                failures.push(format!("{} (direct first: {direct_first}): {e}", row.name));
            }
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
fn two_refusals(row: &Row, direct_first: bool) -> Result<(), String> {
    let code = row.terminal.unwrap();
    let d = tempfile::tempdir().unwrap();
    let mut s = Server {
        id: open(&d.path().join("db")),
        seen: vec![],
        refuse: None,
        error: row.error.clone(),
        refused: false,
        refresh_error: None,
        shaped: row.shaped,
        hold: vec![],
        held: vec![],
        plans: 0,
    };
    s.until("open", completes("o"))?;
    s.submit("sub", json!({"kind":"streamSubscribe","stream":"User:u"}));
    s.until("subscribe", succeeds("sub"))?;
    let subscribed = completed(&s.seen, "sub").unwrap()["value"].clone();
    let subscription = subscribed["state"]["subscriptionId"].clone();
    let observer = subscribed["observerId"].as_str().unwrap().to_string();
    connect(&s, "connect");
    bootstrap(&s, "boot", &subscription);
    s.until("the Bootstrap", succeeds("boot"))?;
    s.hold = vec!["push", "action"];
    write(&s);
    direct(&s, "call", Column::Query, false);
    let start = Instant::now();
    while s.held.len() < 2 {
        if start.elapsed() > BOUND {
            return Err("both requests were never sent".into());
        }
        s.pump();
        std::thread::sleep(Duration::from_millis(1));
    }
    let mut held = std::mem::take(&mut s.held);
    held.sort_by_key(|e| (e["operation"]["route"] == "action") != direct_first);
    for event in &held {
        s.refuse_with(event);
    }
    s.until("the call", completes("call"))?;
    s.until("the status shows the refusal", |seen| {
        bootstrap_phase(seen, &observer)
            .is_some_and(|b| b["phase"] == "failed" && b["error"]["code"] == code)
    })?;
    s.settle(100);
    if s.refusals() != 1 {
        return Err(format!("{} refusal reports", s.refusals()));
    }
    actor::detach(s.id);
    if !actor::wait_closed(s.id, BOUND) {
        return Err("close".into());
    }
    Ok(())
}

fn open(path: &std::path::Path) -> u64 {
    static INIT: std::sync::Once = std::sync::Once::new();
    INIT.call_once(|| {
        axton_sqlite::SqliteStore::set_application_data_directory(
            std::env::temp_dir().join("axton-refusal-matrix-locks"),
        )
        .unwrap()
    });
    let mut schema: Value =
        serde_json::from_str(include_str!("../../../fixtures/schemas/entry.json")).unwrap();
    schema["actions"] = json!([{ "name":"Lookup", "version":1,"kind":"query","inputs":[],"outputs":[]}, {"name":"Write","version":1,"inputs":[{"kind":"model","name":"entry","model":"Entry","operation":"create","cardinality":"single"}],"outputs":[]}]);
    actor::open(
        json!({"type":"open","requestId":"o","path":path,"stream":"User:u","schema":schema}),
        Box::new(|_| {}),
    )
    .unwrap()
}
