//! Retry backoff (AXTON-33) against a fake server that speaks the real socket
//! protocol: every socket gets the handshake acknowledgement frame first, then
//! the page drained from the negotiated head, empty unless commits landed
//! (`Subscriptions::open` in `crates/server/src/live.rs`). By default the fake
//! behaves like the Dart and TypeScript bindings: it never sends `opened` and
//! reports the end of a socket, a normal close included, as a failed result.
use super::{change, plan};
use axton_client::{
    Client, Schema,
    runtime::{ClientRuntime, EffectError, EffectOutcome, Event, HttpRoute, Operation},
    sync::{Control, DeliveryQueue},
    wire,
};
use axton_sqlite::SqliteStore;
use serde_json::json;

/// Base 500 ms, doubling, capped at 30 s.
const GROWING: [u64; 8] = [500, 1000, 2000, 4000, 8000, 16000, 30000, 30000];

/// How the socket ends.
#[derive(Clone, Copy)]
enum End {
    /// A failed socket result: what the bindings send for every end.
    Failed,
    /// The `closed` socket event.
    Closed,
}
use End::{Closed, Failed};

struct Server {
    runtime: ClientRuntime<SqliteStore>,
    control: Control,
    context: wire::RequestContext,
    /// The server's Stream head.
    head: u64,
    clock: u64,
    /// Effects the client issued and has not cancelled, in order.
    effects: Vec<(String, Operation)>,
    /// The retry timer: the timer the client sets right after it reports a
    /// failure. Expiry timers are not retries.
    retry: Option<(String, u64)>,
    socket: String,
    /// The queued Mutation's id, when the client has one to push.
    mutation: Option<u64>,
    /// Socket events like the Dart and TypeScript bindings (no `opened`, every
    /// end a failed result); otherwise `opened` and the `closed` event.
    binding: bool,
}

impl Server {
    /// A client caught up to Stream position 0; the server is at `head`.
    fn new(path: &std::path::Path, head: u64, mutation: bool) -> Self {
        let mut schema: serde_json::Value =
            serde_json::from_str(include_str!("../../../../fixtures/schemas/entry.json")).unwrap();
        schema["actions"] = json!([{
            "name": "Write", "version": 1,
            "inputs": [{"kind": "model", "name": "entry", "model": "Entry",
                "operation": "create", "cardinality": "single"}],
            "outputs": []
        }]);
        let mut client = Client::open(
            SqliteStore::open(path).unwrap(),
            Schema::from_value(schema).unwrap(),
            "User:u",
        )
        .unwrap();
        client.initialize_stream(0, "1").unwrap();
        let context = client.request_context().unwrap();
        let bootstrap = plan(context.clone(), "bootstrap", 0, 0, true);
        let mut queue = DeliveryQueue::new(1_000_000, 4);
        queue
            .receive(&bootstrap.header, &bootstrap.parts, &context, 1)
            .unwrap();
        client.apply_next_delivery(&mut queue, 1).unwrap().unwrap();
        let mutation = mutation.then(|| {
            client
                .transaction(|tx| {
                    tx.submit_mutation(
                        "Write",
                        1,
                        json!({"entry": {"id": "e", "text": "e", "note": null}}),
                    )
                })
                .unwrap()
                .ordinal
        });
        let mut control = Control::new(client.store_status().unwrap());
        control.connect().unwrap();
        let mut server = Self {
            runtime: ClientRuntime::new(client),
            control,
            context,
            head,
            clock: 1,
            effects: vec![],
            retry: None,
            socket: String::new(),
            mutation,
            binding: true,
        };
        server.collect();
        server
    }

    fn collect(&mut self) {
        let mut reported = false;
        for event in self.control.events() {
            let report = matches!(event, Event::Report { .. });
            match event {
                Event::Effect {
                    effect_id,
                    operation: Operation::Timer { millis },
                } if reported => {
                    assert!(self.retry.is_none(), "one retry timer at a time");
                    self.retry = Some((effect_id, millis));
                }
                Event::Effect {
                    effect_id,
                    operation,
                } => self.effects.push((effect_id, operation)),
                Event::CancelEffect { effect_id } => {
                    self.effects.retain(|(id, _)| *id != effect_id)
                }
                _ => {}
            }
            reported = report;
        }
    }

    fn run_store(&mut self) {
        for _ in 0..32 {
            self.collect();
            let jobs = self.control.jobs();
            if jobs.is_empty() {
                return;
            }
            for job in jobs {
                let report = self.runtime.store_worker(job).unwrap();
                self.control.report(report, self.clock).unwrap();
            }
        }
        panic!("Store work did not become idle");
    }

    fn take(&mut self, wanted: impl Fn(&Operation) -> bool) -> (String, Operation) {
        self.collect();
        let at = self
            .effects
            .iter()
            .position(|(_, operation)| wanted(operation))
            .expect("the client must have issued this effect");
        self.effects.remove(at)
    }

    fn take_http(&mut self, route: HttpRoute) -> (String, String) {
        match self
            .take(|operation| matches!(operation, Operation::Http { route: r, .. } if *r == route))
        {
            (id, Operation::Http { body, .. }) => (id, body),
            _ => unreachable!(),
        }
    }

    fn answer(&mut self, id: &str, value: serde_json::Value) {
        let outcome = EffectOutcome {
            ok: true,
            value: Some(value),
            error: None,
        };
        self.control.receive(id, outcome, self.clock).unwrap();
        self.run_store();
    }

    fn fail(&mut self, id: &str, message: &str) {
        let outcome = EffectOutcome {
            ok: false,
            value: None,
            error: Some(EffectError {
                message: message.into(),
                status: Some(503),
                refusal: None,
                retry: false,
                code: None,
            }),
        };
        self.control.receive(id, outcome, self.clock).unwrap();
        self.run_store();
    }

    fn handshake_response(&self) -> String {
        serde_json::to_string(&wire::HandshakeResponse {
            protocol: wire::PROTOCOL,
            store_id: self.context.store_id.clone(),
            stream: self.context.stream.clone(),
            head: self.head,
            projection_generation: "1".into(),
        })
        .unwrap()
    }

    /// The HTTP handshake succeeds; the client opens the socket.
    fn handshake_ok(&mut self) {
        let (id, _) = self.take_http(HttpRoute::Handshake);
        self.answer(&id, json!(self.handshake_response()));
        self.socket = self
            .take(|operation| matches!(operation, Operation::Socket { .. }))
            .0;
    }

    fn handshake_fails(&mut self) {
        let (id, _) = self.take_http(HttpRoute::Handshake);
        self.fail(&id, "handshake unavailable");
    }

    fn frame(&mut self, body: String) {
        let socket = self.socket.clone();
        self.answer(&socket, json!({"event": "message", "body": body}));
    }

    /// The socket connects and the server admits it: the acknowledgement
    /// frame, then the page drained from the head (nothing new).
    fn socket_admitted(&mut self) {
        if !self.binding {
            let socket = self.socket.clone();
            self.answer(&socket, json!({"event": "opened"}));
        }
        self.frame(self.handshake_response());
        let drain = wire::freeze_delivery(
            self.context.clone(),
            format!("drain-{}", self.clock),
            wire::DeliveryPurpose::Sync,
            self.head,
            self.head,
            self.head,
            self.clock + 300_000,
            vec![wire::DeliveryUnit {
                index: 0,
                through: Some(self.head),
                changes: vec![],
            }],
            500,
        )
        .unwrap();
        self.frame(
            serde_json::to_string(&wire::DeliveryResponse {
                header: drain.header,
                parts: drain.parts,
            })
            .unwrap(),
        );
    }

    /// A record commits on the server and the socket delivers it.
    fn commit(&mut self) {
        self.head += 1;
        let delivery = wire::freeze_delivery(
            self.context.clone(),
            format!("live-{}", self.head),
            wire::DeliveryPurpose::Sync,
            self.head - 1,
            self.head,
            self.head,
            self.clock + 300_000,
            vec![wire::DeliveryUnit {
                index: 0,
                through: Some(self.head),
                changes: vec![change(&format!("live-{}", self.head), self.head)],
            }],
            500,
        )
        .unwrap();
        self.frame(
            serde_json::to_string(&wire::DeliveryResponse {
                header: delivery.header,
                parts: delivery.parts,
            })
            .unwrap(),
        );
    }

    fn end_socket(&mut self, end: End) {
        let socket = self.socket.clone();
        match end {
            Failed => self.fail(&socket, "live disconnected: 1001"),
            Closed => self.answer(&socket, json!({"event": "closed"})),
        }
    }

    /// The socket ends the way this client's binding reports it.
    fn end(&mut self) {
        self.end_socket(if self.binding { Failed } else { Closed });
    }

    fn wait(&mut self, millis: u64) {
        self.clock += millis;
    }

    fn fail_pull(&mut self) {
        let (id, _) = self.take_http(HttpRoute::Pull);
        self.fail(&id, "pull unavailable");
    }

    fn answer_pull(&mut self) {
        self.answer_pull_with("pulled")
    }

    /// Answer the pull with record `key` at its end.
    fn answer_pull_with(&mut self, key: &str) {
        let (id, body) = self.take_http(HttpRoute::Pull);
        let request: wire::DeltaRequest = serde_json::from_str(&body).unwrap();
        let delivery = wire::freeze_delivery(
            request.context.clone(),
            format!("pull-{}", request.through),
            wire::DeliveryPurpose::Sync,
            request.after,
            request.through,
            request.through,
            self.clock + 300_000,
            vec![wire::DeliveryUnit {
                index: 0,
                through: Some(request.through),
                changes: vec![change(key, request.through)],
            }],
            500,
        )
        .unwrap();
        self.answer(
            &id,
            json!(
                serde_json::to_string(&wire::DeliveryResponse {
                    header: delivery.header,
                    parts: delivery.parts,
                })
                .unwrap()
            ),
        );
    }

    fn ack_push(&mut self) {
        let (id, body) = self.take_http(HttpRoute::Push);
        let request: wire::MutationRequest = serde_json::from_str(&body).unwrap();
        let key = wire::RecordKey {
            model: "Entry".into(),
            identity: json!({"id": "e"}),
        };
        self.head += 1;
        let receipt = wire::BatchAcknowledgement {
            context: request.context.clone(),
            batch_id: request.batch_id,
            digest: request.digest.clone(),
            results: vec![wire::MutationResult {
                mutation_id: self.mutation.expect("a queued Mutation"),
                outcome: wire::MutationOutcome::Accepted {
                    sync_cursor: self.head,
                    materialization: request.context.materialization.clone(),
                    result: serde_json::Value::Null,
                    targets: vec![wire::SettlementTarget::Stream {
                        key: key.clone(),
                        cursor: self.head,
                        fallback: wire::ReadRecord {
                            key,
                            cursor: (),
                            state: json!({"text": "e", "note": null}),
                        },
                    }],
                },
            }],
        };
        self.answer(&id, json!(serde_json::to_string(&receipt).unwrap()));
    }

    /// No failure was reported since the last retry.
    fn assert_no_failure(&mut self) {
        self.collect();
        assert!(self.retry.is_none(), "no failure is pending");
    }

    /// The retry timer the client set: returns its delay, fires it and leaves
    /// the next handshake pending.
    fn retry(&mut self) -> u64 {
        self.collect();
        let (id, millis) = self.retry.take().expect("a failure must set a retry timer");
        self.wait(millis);
        self.answer(&id, serde_json::Value::Null);
        millis
    }

    /// An admitted socket ends `after` milliseconds later.
    fn socket_ends_after_admitted(&mut self, after: u64) -> u64 {
        self.wait(after);
        self.end();
        self.retry()
    }

    /// One reconnect cycle in which the socket is admitted and then ends
    /// `after` milliseconds later.
    fn admitted_socket(&mut self, after: u64, end: End) -> u64 {
        self.handshake_ok();
        self.socket_admitted();
        self.wait(after);
        self.end_socket(end);
        self.retry()
    }
}

fn server(head: u64) -> (tempfile::TempDir, Server) {
    let directory = tempfile::tempdir().unwrap();
    let server = Server::new(&directory.path().join("db"), head, false);
    (directory, server)
}

#[test]
fn a_socket_that_outlives_a_failed_pull_does_not_reset() {
    // The pull fails, then the socket is closed while the retry waits.
    let (_directory, mut server) = server(5);
    let delays: Vec<_> = (0..8)
        .map(|_| {
            server.handshake_ok();
            server.socket_admitted();
            server.fail_pull();
            server.wait(60_000);
            server.end_socket(Failed);
            server.retry()
        })
        .collect();
    assert_eq!(delays, GROWING);
}

#[test]
fn a_record_delivered_on_the_socket_resets_the_backoff() {
    let (_directory, mut server) = server(0);
    for delay in [500, 1000, 2000] {
        assert_eq!(server.admitted_socket(100, Failed), delay);
    }
    server.handshake_ok();
    server.socket_admitted();
    server.commit();
    server.assert_no_failure();
    assert_eq!(
        server.runtime.client().store_status().unwrap().cursor,
        Some(1)
    );
    server.wait(100);
    server.end_socket(Failed);
    assert_eq!(server.retry(), 500);
}

#[test]
fn an_answered_pull_resets_the_backoff() {
    let (_directory, mut server) = server(5);
    for delay in [500, 1000, 2000] {
        server.handshake_ok();
        server.socket_admitted();
        server.fail_pull();
        assert_eq!(server.retry(), delay);
    }
    server.handshake_ok();
    server.socket_admitted();
    server.answer_pull();
    server.assert_no_failure();
    assert_eq!(
        server.runtime.client().store_status().unwrap().cursor,
        Some(5)
    );
    server.wait(100);
    server.end_socket(Failed);
    assert_eq!(server.retry(), 500);
}

#[test]
fn a_push_acknowledgement_resets_the_backoff() {
    let directory = tempfile::tempdir().unwrap();
    let mut server = Server::new(&directory.path().join("db"), 0, true);
    for delay in [500, 1000, 2000] {
        // The push is sent and never answered.
        assert_eq!(server.admitted_socket(100, Failed), delay);
    }
    server.handshake_ok();
    server.socket_admitted();
    server.ack_push();
    server.assert_no_failure();
    server.wait(100);
    server.end_socket(Failed);
    assert_eq!(server.retry(), 500);
}

impl Server {
    /// `n` failed handshakes in a row.
    fn outage(&mut self, n: usize) -> Vec<u64> {
        (0..n)
            .map(|_| {
                self.handshake_fails();
                self.retry()
            })
            .collect()
    }

    /// Admitted socket, then the pull sent with the reconnect fails `after`
    /// milliseconds later.
    fn pull_fails_after(&mut self, after: u64) -> u64 {
        self.handshake_ok();
        self.socket_admitted();
        self.wait(after);
        self.fail_pull();
        self.retry()
    }

    /// Admitted socket that ends `after` milliseconds later.
    fn socket_ends_after(&mut self, after: u64) -> u64 {
        self.handshake_ok();
        self.socket_admitted();
        self.wait(after);
        self.end();
        self.retry()
    }

    /// After three failed handshakes the socket is admitted, a local write is
    /// pushed `after` milliseconds later, and the push fails a minute later.
    fn push_sent_after_ack_fails(&mut self, after: u64) -> Vec<u64> {
        let mut delays = self.outage(3);
        self.handshake_ok();
        self.socket_admitted();
        self.wait(after);
        self.local_write();
        let (push, _) = self.take_http(HttpRoute::Push);
        self.wait(60_000);
        self.fail(&push, "push unavailable");
        delays.push(self.retry());
        delays
    }

    /// A local write: the client freezes and pushes it.
    fn local_write(&mut self) {
        let call = self
            .runtime
            .client()
            .transaction(|tx| {
                tx.submit_mutation(
                    "Write",
                    1,
                    json!({"entry": {"id": "e", "text": "e", "note": null}}),
                )
            })
            .unwrap();
        self.mutation = Some(call.ordinal);
        self.control.wake();
        self.run_store();
    }
}

/// `n` delays of a counter that only climbs: 500 ms doubling to the 30 s cap.
fn climbing(n: usize) -> Vec<u64> {
    (1..=n as u32)
        .map(|failures| (250u64 << failures.min(7)).min(30000))
        .collect()
}

const HOUR: u64 = 3_600_000;

/// The scenario matrix of the PR: each row is a history, then the event under
/// test; the value is every retry delay the client chose, in order.
#[test]
fn retry_delay_scenario_matrix() {
    type Run = fn(&mut Server) -> Vec<u64>;
    let fresh_failure: Run = |s| vec![s.pull_fails_after(0)];
    let fast_failures: Run = |s| s.outage(8);
    let slow_failures: Run = |s| {
        [
            10_000, 30_000, 60_000, 10_000, 30_000, 60_000, 10_000, 30_000,
        ]
        .into_iter()
        .map(|after| s.pull_fails_after(after))
        .collect()
    };
    let pull_fails_for_minutes: Run = |s| (0..12).map(|_| s.pull_fails_after(0)).collect();
    let dropped_after_ack: Run = |s| (0..8).map(|_| s.socket_ends_after(100)).collect();
    let never_acknowledged: Run = |s| {
        (0..8)
            .map(|_| {
                s.handshake_ok();
                s.wait(60_000);
                s.end();
                s.retry()
            })
            .collect()
    };
    let recovered_idle_then_failure: Run = |s| {
        let mut delays = s.outage(8);
        s.handshake_ok();
        s.socket_admitted();
        s.wait(HOUR);
        s.local_write();
        let (push, _) = s.take_http(HttpRoute::Push);
        s.fail(&push, "push unavailable");
        delays.push(s.retry());
        delays
    };
    let recovered_success_then_failure: Run = |s| {
        let mut delays: Vec<_> = (0..8).map(|_| s.pull_fails_after(0)).collect();
        s.handshake_ok();
        s.socket_admitted();
        s.answer_pull();
        delays.push(s.socket_ends_after_admitted(100));
        delays
    };
    // The 5 s boundary on both paths, after an outage of three failures.
    let socket_ends_just_before: Run = |s| {
        let mut delays = s.outage(3);
        delays.push(s.socket_ends_after(4_999));
        delays
    };
    let socket_ends_at: Run = |s| {
        let mut delays = s.outage(3);
        delays.push(s.socket_ends_after(5_000));
        delays
    };
    let push_sent_just_before: Run = |s| s.push_sent_after_ack_fails(4_999);
    let push_sent_at: Run = |s| s.push_sent_after_ack_fails(5_000);
    let idle_normal_closes: Run = |s| (0..6).map(|_| s.socket_ends_after(10 * 60_000)).collect();
    let clock_stepped_back: Run = |s| {
        s.wait(HOUR);
        let mut delays = s.outage(3);
        s.handshake_ok();
        s.socket_admitted();
        // A wall clock corrected back by a minute.
        s.clock -= 60_000;
        s.end();
        delays.push(s.retry());
        delays
    };
    let suspended_socket_dies: Run = |s| {
        let mut delays = s.outage(3);
        delays.push(s.socket_ends_after(HOUR));
        delays
    };
    let suspended_request_dies: Run = |s| {
        let mut delays = s.outage(3);
        delays.push(s.pull_fails_after(HOUR));
        delays
    };
    let kinds_alternate: Run = |s| {
        (0..12)
            .map(|cycle| match cycle % 4 {
                0 => s.outage(1)[0],
                1 => s.pull_fails_after(0),
                2 => s.socket_ends_after(100),
                _ => {
                    s.handshake_ok();
                    s.wait(60_000);
                    s.end();
                    s.retry()
                }
            })
            .collect()
    };
    let with = |mut delays: Vec<u64>, last: u64| {
        delays.push(last);
        delays
    };
    // (row, server head, binding-style socket events, run, expected delays)
    let rows: Vec<(&str, u64, bool, Run, Vec<u64>)> = vec![
        ("1 fresh failure", 5, true, fresh_failure, vec![500]),
        (
            "2 repeated fast failures",
            0,
            true,
            fast_failures,
            climbing(8),
        ),
        (
            "3 repeated slow failures",
            5,
            true,
            slow_failures,
            climbing(8),
        ),
        (
            "4 healthy socket, pull fails for minutes",
            5,
            true,
            pull_fails_for_minutes,
            climbing(12),
        ),
        (
            "5 socket dropped right after its ack",
            0,
            true,
            dropped_after_ack,
            climbing(8),
        ),
        (
            "5c row 5 with the closed event",
            0,
            false,
            dropped_after_ack,
            climbing(8),
        ),
        (
            "5b socket never acknowledged, times out",
            0,
            true,
            never_acknowledged,
            climbing(8),
        ),
        (
            "6 outage, recovered, idle 1 h, one failure",
            0,
            true,
            recovered_idle_then_failure,
            with(climbing(8), 500),
        ),
        (
            "6a push sent 4,999 ms after the ack fails",
            0,
            true,
            push_sent_just_before,
            climbing(4),
        ),
        (
            "6b push sent 5,000 ms after the ack fails",
            0,
            true,
            push_sent_at,
            vec![500, 1000, 2000, 500],
        ),
        (
            "7 outage, recovered, real success, next failure",
            5,
            true,
            recovered_success_then_failure,
            with(climbing(8), 500),
        ),
        (
            "8a socket ends 4,999 ms after its ack",
            0,
            true,
            socket_ends_just_before,
            climbing(4),
        ),
        (
            "8b socket ends 5,000 ms after its ack",
            0,
            true,
            socket_ends_at,
            vec![500, 1000, 2000, 500],
        ),
        (
            "8c row 8a with the closed event",
            0,
            false,
            socket_ends_just_before,
            climbing(4),
        ),
        (
            "8d row 8b with the closed event",
            0,
            false,
            socket_ends_at,
            vec![500, 1000, 2000, 500],
        ),
        (
            "8 idle, normal 10-minute closes",
            0,
            true,
            idle_normal_closes,
            vec![500; 6],
        ),
        (
            "9/2 opened + closed events",
            0,
            false,
            fast_failures,
            climbing(8),
        ),
        (
            "9/6 opened + closed events",
            0,
            false,
            recovered_idle_then_failure,
            with(climbing(8), 500),
        ),
        (
            "9/8 opened + closed events",
            0,
            false,
            idle_normal_closes,
            vec![500; 6],
        ),
        (
            "10a clock stepped back",
            0,
            true,
            clock_stepped_back,
            climbing(4),
        ),
        (
            "10b suspended 1 h, socket dies",
            0,
            true,
            suspended_socket_dies,
            vec![500, 1000, 2000, 500],
        ),
        (
            "10c suspended 1 h, request in flight dies",
            5,
            true,
            suspended_request_dies,
            climbing(4),
        ),
        (
            "11 failure kinds alternate",
            5,
            true,
            kinds_alternate,
            climbing(12),
        ),
    ];
    let mut wrong = vec![];
    for (row, head, binding, run, expected) in rows {
        let directory = tempfile::tempdir().unwrap();
        let mut server = Server::new(&directory.path().join("db"), head, false);
        server.binding = binding;
        let delays = run(&mut server);
        if delays != expected {
            wrong.push(format!("{row}: {delays:?}, expected {expected:?}"));
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

// A transient host failure (AXTON-40): the server ran out of its own retries
// on a transaction conflict and answered the push `503 {code:
// "transaction.contention"}`. The client keeps the frozen Batch, sends that
// same push again on its own growing, jittered delay, keeps the socket, and
// nothing else sends it sooner.

const CONTENTION: [u64; 7] = [1000, 2000, 4000, 8000, 16000, 30000, 30000];

impl Server {
    fn fail_with(&mut self, id: &str, status: u16, code: Option<&str>) {
        let outcome = EffectOutcome {
            ok: false,
            value: None,
            error: Some(EffectError {
                message: format!("push failed: {status}"),
                status: Some(status),
                refusal: None,
                retry: false,
                code: code.map(str::to_string),
            }),
        };
        self.control.receive(id, outcome, self.clock).unwrap();
        self.run_store();
    }

    /// The push is answered `503 {code: "transaction.contention"}`; returns
    /// the request that was sent.
    fn contend(&mut self) -> wire::MutationRequest {
        let (id, body) = self.take_http(HttpRoute::Push);
        self.fail_with(&id, 503, Some("transaction.contention"));
        serde_json::from_str(&body).unwrap()
    }

    /// A local write of another Entry, `id`.
    fn write(&mut self, id: &str) {
        self.runtime
            .client()
            .transaction(|tx| {
                tx.submit_mutation(
                    "Write",
                    1,
                    json!({"entry": {"id": id, "text": id, "note": null}}),
                )
            })
            .unwrap();
        self.control.wake();
        self.run_store();
    }

    fn issued(&mut self, route: HttpRoute) -> bool {
        self.collect();
        self.effects.iter().any(
            |(_, operation)| matches!(operation, Operation::Http { route: r, .. } if *r == route),
        )
    }
}

/// A connected client whose queued Write has been pushed.
fn pushing() -> (tempfile::TempDir, Server) {
    let directory = tempfile::tempdir().unwrap();
    let mut server = Server::new(&directory.path().join("db"), 0, true);
    server.handshake_ok();
    server.socket_admitted();
    assert!(server.issued(HttpRoute::Push), "the queued Write is pushed");
    (directory, server)
}

#[test]
fn a_contended_push_is_sent_again_alone_after_a_growing_delay() {
    let (_directory, mut server) = pushing();
    let first = server.contend();
    let mut delays = vec![];
    for _ in CONTENTION {
        delays.push(server.retry());
        assert!(
            !server.issued(HttpRoute::Handshake),
            "a contended push does not reconnect"
        );
        let again = server.contend();
        assert_eq!(
            (again.batch_id, &again.digest, again.mutations.len()),
            (first.batch_id, &first.digest, 1),
            "the same frozen Batch"
        );
    }
    assert_eq!(delays, CONTENTION);
    // The socket stayed open: it still delivers.
    server.commit();
    assert_eq!(
        server.runtime.client().store_status().unwrap().cursor,
        Some(1)
    );
    // It settles once the server can run it.
    server.retry();
    server.ack_push();
    server.assert_no_failure();
}

#[test]
fn nothing_sends_a_contended_push_before_its_delay_ends() {
    let (_directory, mut server) = pushing();
    let first = server.contend();
    // A live delivery commits and a new local act is written while it waits.
    server.commit();
    server.write("later");
    assert!(
        !server.issued(HttpRoute::Push),
        "no push before the delay ends"
    );
    assert_eq!(server.retry(), 1000);
    let again = server.contend();
    // The act written later waits behind the frozen Batch.
    assert_eq!((again.batch_id, again.mutations.len()), (first.batch_id, 1));
}

#[test]
fn nothing_sends_a_failed_push_before_the_retry_timer_fires() {
    let (_directory, mut server) = pushing();
    let (push, _) = server.take_http(HttpRoute::Push);
    server.fail_with(&push, 500, Some("server"));
    server.commit();
    assert!(
        !server.issued(HttpRoute::Push),
        "no push before the retry timer fires"
    );
    assert_eq!(server.retry(), 500);
    server.handshake_ok();
    server.socket_admitted();
    assert!(
        server.issued(HttpRoute::Push),
        "sent again after reconnecting"
    );
}

#[test]
fn an_acknowledgement_resets_the_contention_delay() {
    let (_directory, mut server) = pushing();
    server.contend();
    assert_eq!(server.retry(), 1000);
    server.contend();
    assert_eq!(server.retry(), 2000);
    server.ack_push();
    // The accepted Write arrives on the Stream and settles; then the next
    // act is pushed in a new Batch.
    server.answer_pull_with("e");
    server.write("next");
    server.contend();
    assert_eq!(server.retry(), 1000);
}

#[test]
fn seeded_retry_delays_are_jittered_below_their_ceiling() {
    let directory = tempfile::tempdir().unwrap();
    let mut server = Server::new(&directory.path().join("db"), 0, true);
    server.control.seed_jitter(0x5eed);
    let outage = server.outage(8);
    let ceilings = climbing(8);
    for (delay, ceiling) in outage.iter().zip(&ceilings) {
        assert!(
            (ceiling / 2..=*ceiling).contains(delay),
            "{delay} outside [{}, {ceiling}]",
            ceiling / 2
        );
    }
    assert_ne!(outage, ceilings, "jittered");
    server.handshake_ok();
    server.socket_admitted();
    server.contend();
    let mut contended = vec![];
    for _ in CONTENTION {
        contended.push(server.retry());
        server.contend();
    }
    for (delay, ceiling) in contended.iter().zip(CONTENTION) {
        assert!(
            (ceiling / 2..=ceiling).contains(delay),
            "{delay} outside [{}, {ceiling}]",
            ceiling / 2
        );
    }
    assert_ne!(contended, CONTENTION, "jittered");
}

// A refused socket and the push: the socket opens as soon as the HTTP handshake
// answers, so its refusal can arrive before the Store has finished the
// handshake's work, which is what wakes the push.

impl Server {
    /// The HTTP handshake succeeds and the socket is refused before the Store
    /// has run any of the handshake's work.
    fn socket_refused_before_store_work(&mut self, end: End) {
        let (id, _) = self.take_http(HttpRoute::Handshake);
        let answered = EffectOutcome {
            ok: true,
            value: Some(json!(self.handshake_response())),
            error: None,
        };
        self.control.receive(&id, answered, self.clock).unwrap();
        // `end_socket` runs the Store work only after it reported the end.
        self.socket = self
            .take(|operation| matches!(operation, Operation::Socket { .. }))
            .0;
        self.end_socket(end);
    }

    fn pushes(&mut self) -> usize {
        self.collect();
        self.effects
            .iter()
            .filter(|(_, operation)| {
                matches!(
                    operation,
                    Operation::Http {
                        route: HttpRoute::Push,
                        ..
                    }
                )
            })
            .count()
    }
}

#[test]
fn a_socket_refused_before_the_store_work_does_not_hold_the_push() {
    for end in [Failed, Closed] {
        let directory = tempfile::tempdir().unwrap();
        let mut server = Server::new(&directory.path().join("db"), 0, true);
        let mut batches = vec![];
        let mut delays = vec![];
        for _ in 0..3 {
            server.socket_refused_before_store_work(end);
            assert_eq!(server.pushes(), 1, "the queued Write is pushed once");
            // Never answered: the reconnect cancels it and sends it again.
            let (_, body) = server
                .effects
                .iter()
                .find_map(|(id, operation)| match operation {
                    Operation::Http {
                        route: HttpRoute::Push,
                        body,
                    } => Some((id.clone(), body.clone())),
                    _ => None,
                })
                .unwrap();
            let request: wire::MutationRequest = serde_json::from_str(&body).unwrap();
            batches.push((request.batch_id, request.digest, request.mutations.len()));
            delays.push(server.retry());
            assert_eq!(server.pushes(), 0, "the reconnect cancels the push");
        }
        assert!(
            batches.iter().all(|batch| *batch == batches[0]),
            "the same frozen Batch: {batches:?}"
        );
        assert_eq!(delays, [500, 1000, 2000], "the backoff still grows");
        // Answered while the retry waits: it settles without a socket.
        server.socket_refused_before_store_work(end);
        server.ack_push();
        assert_eq!(
            server.pushes(),
            0,
            "an acknowledged Batch is not sent again"
        );
    }
}

#[test]
fn a_write_made_while_only_the_socket_is_down_is_pushed_at_once() {
    let (_directory, mut server) = server(0);
    server.handshake_ok();
    server.socket_admitted();
    server.end_socket(Failed);
    server.local_write();
    assert_eq!(server.pushes(), 1);
    // Another write waits behind the push in flight.
    server.write("later");
    assert_eq!(server.pushes(), 1);
}

#[test]
fn a_push_that_also_fails_waits_for_the_retry_timer() {
    let (_directory, mut server) = server(0);
    server.handshake_ok();
    server.socket_admitted();
    // The network is gone: the socket ends, then the push fails too.
    server.end_socket(Failed);
    server.local_write();
    let (push, _) = server.take_http(HttpRoute::Push);
    server.fail(&push, "offline");
    server.write("later");
    assert_eq!(server.pushes(), 0, "nothing more is sent before the timer");
    assert_eq!(server.retry(), 500, "one failure counted, not two");
    server.handshake_ok();
    assert_eq!(server.pushes(), 1, "sent again after reconnecting");
}

#[test]
fn a_socket_that_ends_after_a_failed_request_does_not_release_the_push() {
    let (_directory, mut server) = pushing();
    let (push, _) = server.take_http(HttpRoute::Push);
    server.fail(&push, "push unavailable");
    server.end_socket(Failed);
    server.write("later");
    assert_eq!(server.pushes(), 0);
    assert_eq!(server.retry(), 500);
}

#[test]
fn a_failed_handshake_holds_the_push() {
    let directory = tempfile::tempdir().unwrap();
    let mut server = Server::new(&directory.path().join("db"), 0, true);
    for delay in [500, 1000, 2000] {
        server.handshake_fails();
        server.write(&format!("offline-{delay}"));
        assert_eq!(server.pushes(), 0, "offline: nothing is pushed");
        assert_eq!(server.retry(), delay);
    }
}
