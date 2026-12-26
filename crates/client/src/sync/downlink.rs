//! Network control, independent of the writer. Inputs are correlated and staged
//! here; only Store reports can advance committed progress or settle Calls.
use super::{DeliveryQueue, StoreCommand, StoreReport};
use crate::{
    Result, invalid,
    runtime::{Diagnostic, EffectOutcome, Event, HttpRoute, Operation, SocketEvent},
    store_file::StoreStatus,
    wire,
};
use std::collections::{BTreeMap, VecDeque};
#[derive(Clone)]
enum Flight {
    Handshake(wire::HandshakeRequest),
    Delta(wire::DeltaRequest),
    Push(wire::MutationRequest),
    Socket,
    Expire,
    Retry,
    /// The push's own retry timer after a transient host failure
    /// ([`CONTENTION`]): firing it sends the frozen Batch again.
    PushRetry,
    Refresh,
}
/// A socket that stayed up this long after the server's acknowledgement
/// frame, with no failure pending, proved the connection healthy. Long enough
/// that a server which acknowledges and then drops keeps backing off; short
/// against real idle timeouts (minutes). A request failure counts only if the
/// request was sent this long after the acknowledgement: the pull and push a
/// reconnect sends at once must keep backing off however slowly they fail.
const HEALTHY_SOCKET_MS: u64 = 5_000;
/// The code of a transient host failure: the server ran out of its own
/// retries on a transaction conflict and answered `503` with it. Only the
/// push is sent again, on its own delay; the connection stays.
pub const CONTENTION: &str = "transaction.contention";
pub struct Control {
    context: wire::RequestContext,
    status: StoreStatus,
    queue: DeliveryQueue,
    flights: BTreeMap<String, Flight>,
    issued: u64,
    connected: bool,
    paused: bool,
    live: bool,
    network_state: Option<(bool, bool)>,
    /// Highest handshake, delivery or accepted receipt head.
    delivery_head: u64,
    bootstrap_prefetch: bool,
    events: Vec<Event>,
    jobs: VecDeque<StoreCommand>,
    applying: bool,
    applying_plan: Option<String>,
    freezing: bool,
    wake_after_needs: bool,
    waiting_push: Option<wire::MutationRequest>,
    /// Consecutive failures since the last evidence of health; sets the retry
    /// delay. Every failure kind counts here, and only work that succeeded
    /// end to end resets it: a pull response, a push acknowledgement, a socket
    /// delivery that advances the committed cursor, or a socket that stayed
    /// healthy for `HEALTHY_SOCKET_MS` before it ended or before the failed
    /// request was sent. The handshake and the socket's acknowledgement frame
    /// are neutral: they succeed on every reconnect.
    failures: u32,
    /// Only the socket has failed since the pending retry timer was set. The
    /// HTTP handshake had succeeded, so a push need not wait for the timer.
    socket_retry: bool,
    /// When the current socket's acknowledgement frame arrived. A failure
    /// sets the retry timer, whose handshake clears it.
    socket_acked_at: Option<u64>,
    /// The latest `now` passed to `receive` or `report`. Every request is sent
    /// from inside one of them, so it is the send time.
    clock: u64,
    /// When each effect in flight was issued.
    sent: BTreeMap<String, u64>,
    epoch: std::sync::Arc<std::sync::atomic::AtomicU64>,
    refresh_auth: bool,
    refreshing: bool,
    refresh_waiters: Vec<Flight>,
    /// Consecutive [`CONTENTION`] answers to the push since its last
    /// acknowledgement; sets the push's own retry delay.
    contended: u32,
    /// Jitter state: `None` (the default) never jitters, so delays are
    /// exact; the runtime seeds it from its entropy.
    jitter: Option<u64>,
}
impl Control {
    pub fn new(status: StoreStatus) -> Self {
        Self::with_bootstrap_prefetch(status, true)
    }
    /// Override default one-page lookahead. Received positions never become Store progress.
    pub fn with_bootstrap_prefetch(status: StoreStatus, enabled: bool) -> Self {
        Self {
            context: status.context.clone(),
            delivery_head: status.cursor.unwrap_or(0),
            bootstrap_prefetch: enabled,
            status,
            queue: DeliveryQueue::new(16 * 1024 * 1024, 32),
            flights: BTreeMap::new(),
            issued: 0,
            connected: false,
            paused: false,
            live: false,
            network_state: None,
            events: vec![],
            jobs: VecDeque::new(),
            applying: false,
            applying_plan: None,
            freezing: false,
            wake_after_needs: false,
            waiting_push: None,
            failures: 0,
            socket_retry: false,
            socket_acked_at: None,
            clock: 0,
            sent: BTreeMap::new(),
            epoch: std::sync::Arc::new(std::sync::atomic::AtomicU64::new(1)),
            refresh_auth: false,
            refreshing: false,
            refresh_waiters: vec![],
            contended: 0,
            jitter: None,
        }
    }
    /// Jitter every retry delay from now on: each is drawn from the upper
    /// half of its ceiling, so clients that failed together do not retry
    /// together.
    pub fn seed_jitter(&mut self, seed: u64) {
        self.jitter = Some(seed);
    }
    /// `ceiling`, or a draw from `[ceiling / 2, ceiling]` once seeded.
    fn jittered(&mut self, ceiling: u64) -> u64 {
        let Some(state) = &mut self.jitter else {
            return ceiling;
        };
        // splitmix64
        *state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = *state;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^= z >> 31;
        ceiling - z % (ceiling / 2 + 1)
    }
    pub fn set_refresh_auth(&mut self, enabled: bool) {
        self.refresh_auth = enabled;
    }
    pub fn connect(&mut self) -> Result<()> {
        self.connected = true;
        self.paused = false;
        self.handshake()
    }
    fn effect(&mut self, flight: Flight, operation: Operation) {
        self.issued += 1;
        let id = format!("control:{}", self.issued);
        self.flights.insert(id.clone(), flight);
        self.sent.retain(|id, _| self.flights.contains_key(id));
        self.sent.insert(id.clone(), self.clock);
        self.events.push(Event::Effect {
            effect_id: id,
            operation,
        });
    }
    fn http<T: serde::Serialize>(
        &mut self,
        flight: Flight,
        route: HttpRoute,
        request: &T,
    ) -> Result<()> {
        let body = serde_json::to_string(request)?;
        self.effect(flight, Operation::Http { route, body });
        Ok(())
    }
    fn handshake(&mut self) -> Result<()> {
        self.socket_acked_at = None;
        self.retire_bootstrap_prefetch();
        self.epoch.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.applying = false;
        self.applying_plan = None;
        self.freezing = false;
        self.wake_after_needs = false;
        self.waiting_push = None;
        let old = self
            .flights
            .iter()
            .filter(|(_, f)| {
                matches!(
                    f,
                    Flight::Socket | Flight::Delta(_) | Flight::Handshake(_) | Flight::Push(_)
                )
            })
            .map(|(id, _)| id.clone())
            .collect::<Vec<_>>();
        for id in old {
            self.flights.remove(&id);
            self.events.push(Event::CancelEffect { effect_id: id });
        }
        let request = wire::HandshakeRequest {
            protocol: wire::PROTOCOL,
            store_id: self.context.store_id.clone(),
            stream: self.context.stream.clone(),
        };
        self.http(
            Flight::Handshake(request.clone()),
            HttpRoute::Handshake,
            &request,
        )
    }
    pub fn stop(&mut self) {
        self.epoch.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.applying = false;
        self.applying_plan = None;
        self.connected = false;
        self.live = false;
        self.socket_acked_at = None;
        self.network_state = None;
        for id in self.flights.keys() {
            self.events.push(Event::CancelEffect {
                effect_id: id.clone(),
            });
        }
        self.flights.clear();
        self.jobs.clear();
        self.freezing = false;
        self.wake_after_needs = false;
        self.waiting_push = None;
        self.refreshing = false;
        self.refresh_waiters.clear();
    }
    pub fn pause(&mut self) {
        self.stop();
        self.paused = true;
    }
    /// Freeze and send the next push, unless one is in flight or a retry
    /// timer is pending: a failed push waits for its timer, whatever else
    /// commits meanwhile. A timer that only the socket set does not hold the
    /// push: a socket refused before the Store finished the handshake's work
    /// would otherwise hold it again on every reconnect.
    pub fn wake(&mut self) {
        if self.connected
            && !self.wake_after_needs
            && !self.freezing
            && !self.flights.values().any(|f| match f {
                Flight::Push(_) | Flight::PushRetry => true,
                Flight::Retry => !self.socket_retry,
                _ => false,
            })
        {
            self.freezing = true;
            self.jobs.push_back(StoreCommand::Freeze)
        }
    }
    pub fn accepts(&self, id: &str) -> bool {
        id.starts_with("control:")
    }
    pub fn events(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.events)
    }
    pub fn jobs(&mut self) -> Vec<StoreCommand> {
        let fence = super::WorkFence {
            context: self.context.clone(),
            epoch: self.epoch.load(std::sync::atomic::Ordering::SeqCst),
            current: self.epoch.clone(),
        };
        self.jobs
            .drain(..)
            .map(|command| StoreCommand::Guarded {
                fence: fence.clone(),
                command: Box::new(command),
            })
            .collect()
    }
    pub fn receive(&mut self, id: &str, outcome: EffectOutcome, now: u64) -> Result<()> {
        self.clock = now;
        let Some(flight) = self.flights.get(id).cloned() else {
            return Ok(());
        };
        if !matches!(flight, Flight::Socket) {
            self.flights.remove(id);
        }
        // A request answered `{"status", "body"}` with a non-2xx status failed,
        // as a direct call's does: a refusal answered that way is one too.
        let outcome = match (&flight, &outcome.value) {
            (
                Flight::Handshake(_) | Flight::Delta(_) | Flight::Push(_),
                Some(serde_json::Value::Object(_)),
            ) if outcome.ok => match crate::runtime::http_body(outcome) {
                Ok(body) => EffectOutcome::success(serde_json::Value::String(body)),
                Err(error) => EffectOutcome {
                    ok: false,
                    value: None,
                    error: Some(error),
                },
            },
            _ => outcome,
        };
        if !outcome.ok {
            // A credential refresh's failure is the application's, never a
            // refusal of the connection.
            if let Some(error) = &outcome.error
                && !matches!(flight, Flight::Refresh)
                && let Some(super::refusal::Refusal { code, status, body }) =
                    super::refusal::classify(error)
            {
                let diagnostic = Diagnostic::Refused {
                    message: error.message.clone(),
                    status,
                    body,
                };
                self.stop();
                self.events.push(Event::Report { diagnostic });
                // After `stop`, so it is the one job left: the runtime fails
                // what waits on this connection's Bootstrap with the refusal.
                self.jobs.push_back(StoreCommand::Refused {
                    code,
                    message: error.message.clone(),
                });
                return Ok(());
            }
            if outcome
                .error
                .as_ref()
                .is_some_and(|e| e.status == Some(401))
                && self.refresh_auth
                && !matches!(flight, Flight::Refresh)
            {
                if let Some(error) = &outcome.error {
                    self.events.push(Event::Report {
                        diagnostic: Diagnostic::Error {
                            message: error.message.clone(),
                            status: error.status,
                        },
                    });
                }
                self.flights.remove(id);
                self.refresh_waiters.push(flight);
                if !self.refreshing {
                    self.refreshing = true;
                    self.effect(Flight::Refresh, Operation::RefreshAuth);
                }
                return Ok(());
            }
            if matches!(flight, Flight::Refresh) {
                self.refreshing = false;
                self.refresh_waiters.clear();
            }
            self.flights.remove(id);
            // A transient host failure: the same frozen Batch goes again on
            // the push's own delay, the connection untouched.
            if let (Flight::Push(_), Some(error)) = (&flight, &outcome.error)
                && error.status == Some(503)
                && error.code.as_deref() == Some(CONTENTION)
            {
                self.events.push(Event::Report {
                    diagnostic: Diagnostic::Error {
                        message: error.message.clone(),
                        status: error.status,
                    },
                });
                if self.connected
                    && !self
                        .flights
                        .values()
                        .any(|f| matches!(f, Flight::PushRetry))
                {
                    self.contended = self.contended.saturating_add(1);
                    let ceiling = (1_000u64 << self.contended.saturating_sub(1).min(5)).min(30_000);
                    let millis = self.jittered(ceiling);
                    self.effect(Flight::PushRetry, Operation::Timer { millis });
                }
                return Ok(());
            }
            // A socket is judged when it ends, a request by when it was sent.
            let evidence = if matches!(flight, Flight::Socket) {
                Some(now)
            } else {
                self.sent.get(id).copied()
            };
            self.reset_if_healthy(evidence);
            let (message, status) = outcome
                .error
                .map_or(("network failed".into(), None), |e| (e.message, e.status));
            self.retry_status(message, status, matches!(flight, Flight::Socket));
            return Ok(());
        }
        if matches!(flight, Flight::Refresh) {
            self.refreshing = false;
            for waiter in std::mem::take(&mut self.refresh_waiters) {
                self.resend(waiter)?;
            }
            return Ok(());
        }
        if matches!(flight, Flight::Expire) {
            self.jobs.push_back(StoreCommand::Cleanup(now));
            return self.schedule(now);
        }
        if matches!(flight, Flight::Retry) {
            self.queue.retry_blocked();
            return self.handshake();
        }
        if matches!(flight, Flight::PushRetry) {
            self.wake();
            return Ok(());
        }
        if matches!(flight, Flight::Socket) {
            match serde_json::from_value::<SocketEvent>(outcome.value.unwrap_or_default())? {
                SocketEvent::Opened => {
                    self.live = true;
                    self.schedule(now)?;
                }
                SocketEvent::Closed | SocketEvent::Overflow => {
                    self.flights.remove(id);
                    self.live = false;
                    // Missing socket fragments cannot be fetched from a server
                    // cache. Retire incomplete ordinary responses immediately;
                    // repair reconstructs current state from committed B/C.
                    self.queue.plans.retain(|_, plan| {
                        (plan.next..plan.header.units.len() as u64)
                            .all(|index| plan.complete(index))
                    });
                    self.schedule(now)?;
                    self.reset_if_healthy(Some(now));
                    self.retry_status("socket closed or overflow".into(), None, true);
                }
                SocketEvent::Message { body } => {
                    let raw: serde_json::Value = serde_json::from_str(&body)?;
                    if raw.get("head").is_some() && raw.get("header").is_none() {
                        let ack = wire::decode::<wire::HandshakeResponse>(body.as_bytes())?;
                        ack.admit(&wire::HandshakeRequest {
                            protocol: wire::PROTOCOL,
                            store_id: self.context.store_id.clone(),
                            stream: self.context.stream.clone(),
                        })?;
                        // Sent first on every socket: neutral, but it starts
                        // the health window `reset_if_healthy` measures.
                        self.socket_acked_at.get_or_insert(now);
                        self.delivery_head = self.delivery_head.max(ack.head);
                        // The socket handshake reports the generation too; one
                        // Store path adopts it like the HTTP handshake's.
                        self.jobs.push_back(StoreCommand::Initialize(ack));
                        self.schedule(now)?;
                        return Ok(());
                    }
                    let response: wire::DeliveryResponse = serde_json::from_str(&body)?;
                    // Socket offers are finite ranges. Authentication fixed the
                    // Stream; local Store/context and plan still need admission.
                    if response.header.bootstrap {
                        return Err(invalid("invalid socket delivery purpose"));
                    }
                    response.header.context.admit_store(&self.context)?;
                    if response.header.context.materialization != self.context.materialization {
                        wire::Validate::validate(&response.header)?;
                        self.delivery_head = self.delivery_head.max(response.header.observed_head);
                        self.schedule(now)?;
                        return Ok(());
                    }
                    // An idle receiver can apply a live offer immediately. While
                    // ordinary delivery is queued, coalesce new
                    // offers into the latest head instead of buffering a response
                    // per commit. Fresh HTTP repair starts at committed B/C.
                    // An HTTP wait alone must not block an eligible live offer.
                    // Fragments of an already admitted response still complete it.
                    let cursor = self.status.cursor.unwrap_or(0);
                    let advances_prefix =
                        response.header.after <= cursor && response.header.through > cursor;
                    if !self.queue.plans.contains_key(&response.header.plan_id)
                        && (!self.queue.plans.is_empty()
                            || (!advances_prefix
                                && self.flights.values().any(|f| matches!(f, Flight::Delta(_)))))
                    {
                        DeliveryQueue::validate_offer(
                            &response.header,
                            &response.parts,
                            &self.context,
                            now,
                        )?;
                        let _span = tracing::info_span!(target: "axton::client", "delivery.coalesce", observedHead = response.header.observed_head, committedCursor = self.status.cursor.unwrap_or(0)).entered();
                        self.delivery_head = self.delivery_head.max(response.header.observed_head);
                        self.schedule(now)?;
                        return Ok(());
                    }
                    self.queue
                        .receive(&response.header, &response.parts, &self.context, now)?;
                    // Real data the Store can apply now. The page the server
                    // drains from its head on every socket covers nothing new
                    // and does not count.
                    if advances_prefix {
                        self.failures = 0;
                    }
                    self.delivery_head = self.delivery_head.max(response.header.observed_head);
                    self.schedule(now)?;
                }
            }
            return Ok(());
        }
        let body = match outcome.value {
            Some(serde_json::Value::String(body)) => body,
            Some(serde_json::Value::Object(v)) => v
                .get("body")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| invalid("HTTP body required"))?
                .into(),
            _ => return Err(invalid("HTTP body required")),
        };
        match flight {
            Flight::Handshake(request) => {
                let response = wire::decode::<wire::HandshakeResponse>(body.as_bytes())?;
                response.admit(&request)?;
                self.delivery_head = self.delivery_head.max(response.head);
                // Not reset here: a handshake that succeeds before a failing
                // request must not restart the backoff. Pull and push reset it.
                self.jobs.push_back(StoreCommand::Initialize(response));
                // Socket reception is live immediately, before Store SQL runs.
                self.effect(
                    Flight::Socket,
                    Operation::Socket {
                        subscribe: serde_json::to_string(&request)?,
                    },
                );
            }
            Flight::Delta(request) => {
                let response: wire::DeliveryResponse = serde_json::from_str(&body)?;
                response.admit(&request, &self.context)?;
                response.require_complete()?;
                self.delivery_head = self.delivery_head.max(response.header.observed_head);
                let speculative =
                    request.bootstrap && request.after > self.status.bootstrap_cursor.unwrap_or(0);
                if speculative {
                    if !self.queue.receive_prefetched(
                        &response.header,
                        &response.parts,
                        &self.context,
                        now,
                    )? {
                        // Retry from committed B after the current page finishes.
                        // Do not repeatedly fetch a successor that cannot fit.
                        self.bootstrap_prefetch = false;
                    }
                } else {
                    self.queue
                        .receive(&response.header, &response.parts, &self.context, now)?;
                }
                // Admitted, complete and staged: the pull worked end to end.
                self.failures = 0;
                self.schedule(now)?;
            }
            Flight::Push(request) => {
                let receipt = wire::decode::<wire::BatchAcknowledgement>(body.as_bytes())?;
                if receipt.context != request.context
                    || receipt.batch_id != request.batch_id
                    || receipt.digest != request.digest
                {
                    return Err(invalid("Batch acknowledgement correlation mismatch"));
                }
                self.failures = 0;
                self.contended = 0;
                // Settlement evidence arrives only through the Stream. Raising
                // the head lets an idle socket's Store pull (C, syncCursor].
                for result in &receipt.results {
                    if let wire::MutationOutcome::Accepted { sync_cursor, .. } = result.outcome {
                        self.delivery_head = self.delivery_head.max(sync_cursor);
                    }
                }
                self.jobs.push_back(StoreCommand::Acknowledge(receipt));
            }
            _ => {}
        }
        Ok(())
    }
    fn resend(&mut self, flight: Flight) -> Result<()> {
        match flight {
            Flight::Handshake(request) => self.http(
                Flight::Handshake(request.clone()),
                HttpRoute::Handshake,
                &request,
            ),
            Flight::Delta(request) => {
                self.http(Flight::Delta(request.clone()), HttpRoute::Pull, &request)
            }
            Flight::Push(request) => {
                self.http(Flight::Push(request.clone()), HttpRoute::Push, &request)
            }
            Flight::Socket => self.handshake(),
            _ => Ok(()),
        }
    }
    /// Before a failure counts: if the current socket had been acknowledged
    /// `HEALTHY_SOCKET_MS` before `at` (the socket's end, or the failed
    /// request's send time) with no failure since, the connection was proven
    /// healthy however old the counter is, so this failure starts from the
    /// base delay. A clock that stepped back proves nothing.
    fn reset_if_healthy(&mut self, at: Option<u64>) {
        let healthy = self
            .socket_acked_at
            .zip(at)
            .is_some_and(|(acked, at)| at.saturating_sub(acked) >= HEALTHY_SOCKET_MS);
        if healthy && !self.flights.values().any(|f| matches!(f, Flight::Retry)) {
            self.failures = 0;
        }
    }
    fn retry(&mut self, message: String) {
        self.retry_status(message, None, false)
    }
    /// `socket`: the socket failed, not a request or the Store.
    fn retry_status(&mut self, message: String, status: Option<u16>, socket: bool) {
        self.events.push(Event::Report {
            diagnostic: Diagnostic::Error { message, status },
        });
        let pending = self.flights.values().any(|f| matches!(f, Flight::Retry));
        self.socket_retry = socket && (self.socket_retry || !pending);
        if self.connected && !pending {
            self.failures = self.failures.saturating_add(1);
            let ceiling = (250u64.saturating_mul(1u64 << self.failures.min(7))).min(30000);
            let millis = self.jittered(ceiling);
            self.effect(Flight::Retry, Operation::Timer { millis });
        }
    }
    pub fn network_error(&mut self, message: String) {
        self.retry(message)
    }
    pub fn failed(&mut self, message: String) {
        self.retire_bootstrap_prefetch();
        if let Some(id) = self.applying_plan.take()
            && let Some(p) = self.queue.plans.get_mut(&id)
        {
            p.blocked = true;
        }
        self.applying = false;
        self.freezing = false;
        self.retry(message)
    }
    pub fn report(&mut self, report: StoreReport, now: u64) -> Result<()> {
        self.clock = now;
        match report {
            StoreReport::Obsolete => return Ok(()),
            StoreReport::Guarded { fence, report } => {
                if !fence.current() || fence.context != self.context {
                    return Ok(());
                }
                return match *report {
                    Ok(report) => self.report(report, now),
                    Err(message) => {
                        self.failed(message);
                        Ok(())
                    }
                };
            }
            StoreReport::Snapshot(status) => {
                if status.context != self.context {
                    // A reset or an upgrade put the Store in a new context.
                    // Staging of the old one is void.
                    self.queue = DeliveryQueue::new(16 * 1024 * 1024, 32);
                    self.applying = false;
                    self.applying_plan = None;
                    if status.context.store_id == self.context.store_id {
                        // An upgrade: the same Store in a new materialization.
                        // Pulls and applies of the old context are dropped and
                        // a Freeze in flight returns obsolete; a push in flight
                        // still acknowledges. Scheduling continues from the
                        // committed positions with no second handshake.
                        let pulls = self
                            .flights
                            .iter()
                            .filter(|(_, f)| matches!(f, Flight::Delta(r) if r.context != status.context))
                            .map(|(id, _)| id.clone())
                            .collect::<Vec<_>>();
                        for id in pulls {
                            self.flights.remove(&id);
                            self.events.push(Event::CancelEffect { effect_id: id });
                        }
                        self.jobs
                            .retain(|job| !matches!(job, StoreCommand::Apply { .. }));
                        // A pull parked for an auth refresh would be resent in
                        // the old context and fail admission.
                        self.refresh_waiters.retain(
                            |flight| !matches!(flight, Flight::Delta(r) if r.context != status.context),
                        );
                        self.freezing = false;
                        self.waiting_push = None;
                    } else {
                        let reconnect = self.connected;
                        self.stop();
                        self.delivery_head = status.cursor.unwrap_or(0);
                        self.context = status.context.clone();
                        if reconnect {
                            self.connect()?;
                        }
                    }
                }
                self.context = status.context.clone();
                self.status = status;
                self.wake_after_needs = true;
                self.jobs.push_back(StoreCommand::Needs);
            }
            StoreReport::Needs { status } => {
                if let Some(status) = status {
                    self.status = status;
                    // Receipt acknowledgement can freeze before settlement makes
                    // lifecycle dependents ready. Wake only after durable progress.
                    self.wake_after_needs = true;
                }
                let wake = std::mem::take(&mut self.wake_after_needs);
                if let Some(request) = self.waiting_push.take() {
                    self.http(Flight::Push(request.clone()), HttpRoute::Push, &request)?;
                }
                if wake {
                    self.wake();
                }
            }
            StoreReport::Frozen(request) => {
                self.freezing = false;
                if let Some(request) = request {
                    if self.wake_after_needs {
                        self.waiting_push = Some(request);
                    } else {
                        self.http(Flight::Push(request.clone()), HttpRoute::Push, &request)?;
                    }
                }
            }
            StoreReport::Halted(message) => {
                // Report once and stop: a retry would hit the same state.
                self.stop();
                self.events.push(Event::Report {
                    diagnostic: Diagnostic::Error {
                        message,
                        status: None,
                    },
                });
                return Ok(());
            }
            StoreReport::ActivePlans(active) => {
                self.queue
                    .plans
                    .retain(|id, p| p.next == 0 || active.contains(id));
            }
            StoreReport::Committed {
                status,
                plan,
                active_plans,
                ..
            } => {
                if let Some(active) = active_plans {
                    self.queue
                        .plans
                        .retain(|id, p| p.next == 0 || active.contains(id));
                }
                self.status = status;
                self.wake_after_needs = true;
                self.jobs.push_back(StoreCommand::Needs);
                if let Some((id, next)) = plan {
                    self.applying = false;
                    self.applying_plan = None;
                    if let Some(p) = self.queue.plans.get_mut(&id) {
                        p.next = next;
                        p.parts.retain(|(unit, _), _| *unit >= next);
                        if next >= p.header.units.len() as u64 {
                            self.queue.plans.remove(&id);
                        }
                    }
                }
            }
        }
        self.schedule(now)
    }
    fn retire_bootstrap_prefetch(&mut self) {
        let committed = self.status.bootstrap_cursor.unwrap_or(0);
        let future = self
            .flights
            .iter()
            .filter_map(|(id, flight)| match flight {
                Flight::Delta(r) if r.bootstrap && r.after > committed => Some(id.clone()),
                _ => None,
            })
            .collect::<Vec<_>>();
        for id in future {
            self.flights.remove(&id);
            self.events.push(Event::CancelEffect { effect_id: id });
        }
        self.refresh_waiters.retain(
            |flight| !matches!(flight, Flight::Delta(r) if r.bootstrap && r.after > committed),
        );
        self.queue
            .plans
            .retain(|_, p| !p.header.bootstrap || p.header.after <= committed);
    }
    fn bootstrap_prefetch_after(&self, committed: u64, through: u64) -> Option<u64> {
        if !self.bootstrap_prefetch {
            return None;
        }
        let mut pages = self.queue.plans.values().filter(|p| {
            p.header.bootstrap && p.header.context == self.context && p.header.through > committed
        });
        let current = pages.next()?;
        if pages.next().is_some()
            || current.blocked
            || current.header.after > committed
            || (current.next..current.header.units.len() as u64)
                .any(|index| !current.complete(index))
        {
            return None;
        }
        let end = current.header.through;
        (end > committed && end < through).then_some(end)
    }
    fn schedule(&mut self, now: u64) -> Result<()> {
        if !self.connected || self.paused {
            return Ok(());
        }
        let before = self.queue.len();
        self.queue.expire(now);
        if before != self.queue.len() {
            self.jobs.push_back(StoreCommand::Cleanup(now));
        }
        if let Some(expires) = self.queue.plans.values().map(|p| p.header.expires_at).min()
            && !self.flights.values().any(|f| matches!(f, Flight::Expire))
        {
            self.effect(
                Flight::Expire,
                Operation::Timer {
                    millis: expires.saturating_sub(now).max(1),
                },
            );
        }
        let state = (
            self.live,
            self.status.cursor.is_none_or(|c| c < self.delivery_head),
        );
        if self.network_state != Some(state) {
            self.network_state = Some(state);
            self.jobs.push_back(StoreCommand::NetworkState {
                live: state.0,
                catching_up: state.1,
            });
        }
        if !self.applying {
            for (id, p) in &self.queue.plans {
                if p.blocked
                    || self.queue.plans.values().any(|blocked| {
                        blocked.blocked && blocked.header.bootstrap == p.header.bootstrap
                    })
                {
                    continue;
                }
                let position = if p.header.bootstrap {
                    self.status.bootstrap_cursor.unwrap_or(0)
                } else {
                    self.status.cursor.unwrap_or(0)
                };
                if p.header.after > position {
                    continue;
                }
                if p.unit(p.next)?.is_some() {
                    let mut queue = DeliveryQueue::new(16 * 1024 * 1024, 32);
                    queue.plans.insert(id.clone(), p.worker_snapshot());
                    self.jobs.push_back(StoreCommand::Apply {
                        plan_id: id.clone(),
                        queue,
                        now,
                    });
                    self.applying = true;
                    self.applying_plan = Some(id.clone());
                    break;
                }
            }
        }
        if self
            .flights
            .values()
            .chain(self.refresh_waiters.iter())
            .any(|f| matches!(f, Flight::Delta(_)))
        {
            return Ok(());
        }
        if self.status.start_cursor.is_none() {
            return Ok(());
        }
        let bootstrap = self.status.bootstrap_cursor != self.status.start_cursor;
        let after = if bootstrap {
            self.status.bootstrap_cursor.unwrap_or(0)
        } else {
            self.status.cursor.unwrap_or(0)
        };
        let through = if bootstrap {
            self.status.start_cursor.unwrap()
        } else {
            self.delivery_head
        };
        if self.queue.plans.values().any(|p| {
            p.header.bootstrap == bootstrap && p.header.after <= after && p.header.through >= after
        }) {
            if bootstrap && let Some(after) = self.bootstrap_prefetch_after(after, through) {
                let request = wire::DeltaRequest {
                    context: self.context.clone(),
                    after,
                    through,
                    bootstrap: true,
                };
                self.http(Flight::Delta(request.clone()), HttpRoute::Pull, &request)?;
            }
            return Ok(());
        }
        if bootstrap || after < through {
            let request = wire::DeltaRequest {
                context: self.context.clone(),
                after,
                through,
                bootstrap,
            };
            self.http(Flight::Delta(request.clone()), HttpRoute::Pull, &request)?;
        }
        Ok(())
    }
}
