//! Retry backoff (AXTON-33) against a fake server that speaks the real socket
//! protocol: every socket gets the handshake acknowledgement frame first, then
//! the page drained from the negotiated head, empty unless commits landed
//! (`Subscriptions::open` in `crates/server/src/live.rs`). Like the Dart and
//! TypeScript bindings, the fake never sends `opened` and by default reports
//! the end of a socket, a normal close included, as a failed result.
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

    fn wait(&mut self, millis: u64) {
        self.clock += millis;
    }

    fn fail_pull(&mut self) {
        let (id, _) = self.take_http(HttpRoute::Pull);
        self.fail(&id, "pull unavailable");
    }

    fn answer_pull(&mut self) {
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
                changes: vec![change("pulled", request.through)],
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
fn a_pull_that_keeps_failing_behind_a_healthy_socket_backs_off() {
    // The handshake and the socket's acknowledgement succeed every time.
    let (_directory, mut server) = server(5);
    let delays: Vec<_> = (0..8)
        .map(|_| {
            server.handshake_ok();
            server.socket_admitted();
            server.fail_pull();
            server.retry()
        })
        .collect();
    assert_eq!(delays, GROWING);
}

#[test]
fn a_socket_dropped_right_after_its_acknowledgement_backs_off() {
    let (_directory, mut server) = server(0);
    let delays: Vec<_> = [
        Failed, Closed, Failed, Closed, Failed, Closed, Failed, Closed,
    ]
    .into_iter()
    .map(|end| server.admitted_socket(100, end))
    .collect();
    assert_eq!(delays, GROWING);
}

#[test]
fn an_idle_socket_the_server_closes_after_the_minimum_reconnects_at_the_base_delay() {
    let (_directory, mut server) = server(0);
    let delays: Vec<_> = [
        Failed, Closed, Failed, Closed, Failed, Closed, Failed, Closed,
    ]
    .into_iter()
    .map(|end| server.admitted_socket(5_000, end))
    .collect();
    assert_eq!(delays, [500; 8]);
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

#[test]
fn every_failure_kind_shares_one_counter_whatever_succeeds_in_between() {
    // Each cycle something succeeds (a handshake, an acknowledgement frame,
    // the drained page, a socket that stays up) but no work does.
    let (_directory, mut server) = server(5);
    let mut delays = vec![];
    for cycle in 0..12 {
        match cycle % 4 {
            0 => server.handshake_fails(),
            1 => {
                server.handshake_ok();
                server.socket_admitted();
                server.fail_pull();
            }
            2 => {
                server.handshake_ok();
                server.socket_admitted();
                server.wait(100);
                server.end_socket(Closed);
            }
            _ => {
                // The socket never connects; it times out after a minute.
                server.handshake_ok();
                server.wait(60_000);
                server.end_socket(Failed);
            }
        }
        delays.push(server.retry());
    }
    assert_eq!(
        delays,
        [
            500, 1000, 2000, 4000, 8000, 16000, 30000, 30000, 30000, 30000, 30000, 30000
        ]
    );
}

#[test]
fn a_long_healthy_socket_restarts_the_backoff_for_the_next_failure() {
    // An outage leaves the counter at the cap; the client then recovers and
    // its socket stays up idle for an hour without ending.
    let (_directory, mut server) = server(0);
    for _ in 0..8 {
        server.handshake_fails();
        server.retry();
    }
    server.handshake_ok();
    server.socket_admitted();
    server.wait(3_600_000);
    // A local write; its push fails once.
    let call = server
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
    server.mutation = Some(call.ordinal);
    server.control.wake();
    server.run_store();
    let (push, _) = server.take_http(HttpRoute::Push);
    server.fail(&push, "push unavailable");
    assert_eq!(server.retry(), 500);
}
