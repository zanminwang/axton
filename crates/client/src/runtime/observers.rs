//! Observers: subscription status, Bootstrap waiters and local watches
//! ([#134](https://github.com/zanminwang/axton/issues/134),
//! [#150](https://github.com/zanminwang/axton/issues/150),
//! [#151](https://github.com/zanminwang/axton/issues/151)).
//!
//! The runtime publishes each observer's state as an
//! [`Event::ObserverChanged`] snapshot, emitted only when it differs from the
//! last one emitted for that observer. Snapshots are published at the end of
//! the unit that changed them - after its commit and its task completions -
//! and, for transport facts, right after the effect result that reported
//! them.
//!
//! **Subscription status.** One observer per persistent subscription
//! identity, registered by `streamSubscribe`. Its `connection` is projected
//! from the runtime-owned connection: no connection, or a paused one, is
//! `offline`; no open session is `connecting`; a catch-up request out is
//! `catching-up`; a session whose handshake covered the Stream is `live`,
//! otherwise `connecting`. The handshake's coverage belongs to the session
//! that acknowledged it and to the registration it covered: a removal forgets
//! its Stream, so a registration created after it is `connecting` until a
//! session of its own acknowledges it. `initialization` is `ready` once the
//! stored starting boundary exists, re-read whenever the Downlink worker
//! commits for the Stream. `bootstrap` is the last committed run of the
//! identity, which never moves backwards within a run; a `requested` run with
//! no starting boundary is `waiting-for-initialization`.
//!
//! **Bootstrap waiters.** `streamBootstrap` registers (or explicitly retries)
//! the durable load and parks its task on the run the registration answered
//! with. The task completes with `null` when a committed transition of that
//! run is `complete`, fails with the run's stored `{code, message}` when it is
//! `failed`, and fails `bootstrap.superseded` once a later run of the same
//! identity is observed: a waiter never resolves from another run's outcome.
//! A removal or a rebuild fails the identity's waiters `subscription.closed`,
//! the runtime's close fails them `client_closed`; waiting for connectivity is
//! not failure and has no timeout. A refusal that stops the connection
//! (`sync::refusal`, on the lanes or a direct call) is not connectivity:
//! until the next `connect` every waiter and every new call fails with its
//! `{code, message}` (`sync::refusal`: `store.binding`, `stream.forbidden`,
//! `protocol.unsupported`, the admission body's `code`, else
//! `connection.refused`), and the status shows `failed` with it - for a
//! complete run too, whose rows no longer follow the server. The durable run
//! is untouched: the next `connect` shows it again.
//!
//! **Watches.** `watch {model, spec}` runs the query on the committed reader,
//! answers its observer id and publishes the rows. Committed Model keys refresh
//! only those identities in its authoritative result cache; metadata-only commits
//! do no Model reads. Unknown/bulk changes conservatively refresh the full result.
//! It publishes only a result that differs from the last one. A refresh that fails is reported
//! and the watch stays. A callback transaction's writes are invisible to a
//! watch until they commit: nothing re-runs while the session is open.
//! A watched SQL statement (`watchSql`) is published here beside them, but
//! re-runs only after a commit that writes a table it reads (`sql_watches`).
use super::*;
use crate::changes::ModelChange;
use crate::{BootstrapPhase, BootstrapState, ClientStore};
use std::collections::BTreeSet;

const SUPERSEDED: &str = "bootstrap.superseded";
const CLIENT_CLOSED: &str = "client_closed";

#[derive(Default)]
pub(super) struct Observers {
    /// A commit landed since observers last published.
    pub(super) stale: bool,
    /// Every subscription identity this runtime observes or waits on, by
    /// `subscriptionId`.
    registrations: BTreeMap<u64, Registration>,
    /// Watches by the number behind their observer id: registration order.
    watches: BTreeMap<u64, Watch>,
    /// The Streams the handshake of the session of this epoch covered.
    acknowledged: Option<(u64, BTreeSet<String>)>,
    /// The `{code, message}` of the refusal that stopped the connection,
    /// until the next `connect`.
    refused: Option<(String, String)>,
    /// Watched read-only SQL, re-run by the tables it reads.
    pub(super) sql: super::sql_watches::SqlWatches,
}

struct Registration {
    stream: String,
    /// The observer publishing its status, once `streamSubscribe` named it; a
    /// registration only waited on by `streamBootstrap` publishes nothing.
    observer: Option<String>,
    /// A durable starting boundary exists.
    ready: bool,
    /// The last committed run observed.
    run: Option<BootstrapState>,
    waiters: Vec<Waiter>,
    /// The status last published.
    published: Option<Value>,
}

/// One parked `streamBootstrap` task, attached to the run it registered.
struct Waiter {
    run: u64,
    request_id: String,
}

struct Watch {
    model: String,
    filter: Value,
    rows: Value,
    /// `rows` were published.
    published: bool,
    generation: u64,
    // A failed read must not discard the invalidation it could not consume.
    retry_full: bool,
    /// Only callers that negotiated this protocol receive patches.
    delta_delivery: bool,
    version: u64,
    /// None means the next publication must carry the complete cache.
    /// Otherwise these edits apply sequentially to the last published result.
    splices: Option<Vec<Value>>,
}

impl Watch {
    fn replace(&mut self, rows: Value) {
        let compare = tracing::info_span!(target: "axton::client", "watch.compare", changed = tracing::field::Empty);
        let changed = {
            let _compare = compare.enter();
            self.rows != rows
        };
        compare.record("changed", changed);
        if changed {
            self.rows = rows;
            self.published = false;
            self.splices = None;
        }
    }

    fn update_keys(
        &mut self,
        model: &axton_core::ModelDescriptor,
        updates: Vec<(Value, Option<Value>)>,
    ) {
        let rows = self.rows.as_array_mut().expect("watch cache is an array");
        let compare = tracing::info_span!(target: "axton::client", "watch.compare", changed = tracing::field::Empty);
        let edits = {
            let _compare = compare.enter();
            updates
                .into_iter()
                .filter(|(identity, row)| {
                    match rows.binary_search_by(|old| {
                        crate::query::compare_identity(model, old, identity)
                    }) {
                        Ok(index) => row.as_ref() != Some(&rows[index]),
                        Err(_) => row.is_some(),
                    }
                })
                .collect::<Vec<_>>()
        };
        compare.record("changed", !edits.is_empty());
        if edits.is_empty() {
            return;
        }
        let _update = tracing::info_span!(target: "axton::client", "watch.update").entered();
        for (identity, row) in edits {
            let (index, delete_count, inserted) = match (
                rows.binary_search_by(|old| crate::query::compare_identity(model, old, &identity)),
                row,
            ) {
                (Ok(index), Some(row)) => {
                    rows[index] = row.clone();
                    (index, 1, vec![row])
                }
                (Ok(index), None) => {
                    rows.remove(index);
                    (index, 1, vec![])
                }
                (Err(index), Some(row)) => {
                    rows.insert(index, row.clone());
                    (index, 0, vec![row])
                }
                (Err(_), None) => continue,
            };
            if self.delta_delivery
                && let Some(splices) = &mut self.splices
            {
                splices.push(json!({"index":index,"deleteCount":delete_count,"rows":inserted}));
            }
        }
        self.published = false;
    }
}

/// How far a run has got: a transition never moves the status backwards.
fn rank(phase: BootstrapPhase) -> u8 {
    match phase {
        BootstrapPhase::NotRequested => 0,
        BootstrapPhase::Requested => 1,
        BootstrapPhase::Loading => 2,
        BootstrapPhase::CatchingUp => 3,
        BootstrapPhase::Complete | BootstrapPhase::Failed => 4,
    }
}

impl Registration {
    fn new(stream: String) -> Self {
        Self {
            stream,
            observer: None,
            ready: false,
            run: None,
            waiters: vec![],
            published: None,
        }
    }
    /// The public phase of the stored run and its failure, without the
    /// stored record summaries. While a refusal stops the connection, a run
    /// shows as failed with it, a complete one too: its rows stay, but no
    /// longer follow the server. The next `connect` shows the stored phase.
    fn bootstrap(&self, refused: Option<&(String, String)>) -> Value {
        let Some(run) = &self.run else {
            return json!({"phase": "not-requested", "error": null});
        };
        if let Some((code, message)) = refused {
            return json!({"phase": "failed", "error": {"code": code, "message": message}});
        }
        let phase = match run.state {
            BootstrapPhase::NotRequested => "not-requested",
            BootstrapPhase::Requested if !self.ready => "waiting-for-initialization",
            BootstrapPhase::Requested | BootstrapPhase::Loading => "loading",
            BootstrapPhase::CatchingUp => "catching-up",
            BootstrapPhase::Complete => "complete",
            BootstrapPhase::Failed => "failed",
        };
        let error = run.error.as_ref().map_or(
            Value::Null,
            |e| json!({"code": e.code, "message": e.message}),
        );
        json!({"phase": phase, "error": error})
    }
    fn status(&self, connection: &str, refused: Option<&(String, String)>) -> Value {
        json!({
            "active": connection != "stopped",
            "initialization": if self.ready { "ready" } else { "pending" },
            "connection": connection,
            "bootstrap": self.bootstrap(refused),
        })
    }
    fn snapshot(&self, id: u64, status: Value) -> Value {
        json!({"kind": "subscription", "stream": self.stream, "subscriptionId": id, "status": status})
    }
}

impl<S: ClientStore + 'static> ClientRuntime<S> {
    // --- Subscriptions -----------------------------------------------------

    /// `streamSubscribe {stream}`: register durable intent, and observe the
    /// identity the commit answered with. Repeated calls for one identity
    /// answer the same observer.
    pub(super) fn subscribe_stream(&mut self, stream: &str) -> std::result::Result<Value, String> {
        let state = self
            .client
            .subscription_state(stream)
            .map_err(|e| e.to_string())?
            .ok_or_else(|| "foreign Stream".to_string())?;
        let id = state.subscription_id;
        let known = self.observers.registrations.contains_key(&id);
        let observer = match self
            .observers
            .registrations
            .get(&id)
            .and_then(|r| r.observer.clone())
        {
            Some(observer) => observer,
            None => self.issue()?.to_string(),
        };
        let registration = self
            .observers
            .registrations
            .entry(id)
            .or_insert_with(|| Registration::new(state.stream.clone()));
        registration.observer = Some(observer.clone());
        registration.ready = state.starting_cursor.is_some();
        if !known {
            // A load of this identity may already be running or finished from
            // before this runtime: its status needs no new transition.
            match self.client.bootstrap_state(&state.stream, id) {
                Ok(run) => self.observe_run(run),
                Err(e) => self.error(e.to_string()),
            }
        }
        Ok(json!({"state": state, "observerId": observer}))
    }

    /// `streamBootstrap {stream, subscriptionId}`: register the load, or
    /// explicitly retry a failed one, and wait for the run it answered with.
    /// `None` while the task waits; a completed run answers at once.
    pub(super) fn bootstrap_stream(
        &mut self,
        request_id: &str,
        command: &Command,
    ) -> Option<std::result::Result<Value, String>> {
        let generation = self.client.generation();
        let answered = match command {
            Command::StreamBootstrap {
                stream,
                subscription_id,
            } => self.client.bootstrap_state(stream, *subscription_id),
            _ => Err(crate::invalid("invalid Bootstrap command")),
        };
        self.committed_since(generation, "observers");
        let state = match answered {
            Ok(state) => state,
            Err(e) => return Some(Err(e.to_string())),
        };
        let (stream, id, run) = (state.stream.clone(), state.subscription_id, state.run);
        self.observers
            .registrations
            .entry(id)
            .or_insert_with(|| Registration::new(stream.clone()));
        // A refusal stopped the connection: the call fails with it at once,
        // whatever the stored run, and the load runs after the next `connect`.
        if let Some((code, message)) = self.observers.refused.clone() {
            self.observe_run(state);
            self.fail(
                request_id.to_string(),
                message.clone(),
                json!({"code": code, "message": message}),
            );
            return None;
        }
        if state.state == BootstrapPhase::Complete {
            self.observe_run(state);
            return Some(Ok(Value::Null));
        }
        if let Some(registration) = self.observers.registrations.get_mut(&id) {
            registration.waiters.push(Waiter {
                run,
                request_id: request_id.to_string(),
            });
        }
        self.observe_run(state);
        // Whatever committed for this identity since the registration's own
        // answer settles the waiter now rather than never.
        match self.client.bootstrap_state(&stream, id) {
            Ok(stored) => self.observe_run(stored),
            Err(e) => self.error(e.to_string()),
        }
        None
    }

    /// A refusal stopped the connection (`StoreCommand::Refused` from the
    /// lanes, or a direct call's refusal): every
    /// parked Bootstrap fails with `{code, message}`, and so does every
    /// later one until `connect`. A refusal that arrives after a new
    /// `connect` belongs to the old connection and is ignored.
    pub(super) fn refuse_bootstraps(&mut self, code: String, message: String) {
        if self.connection.is_some() {
            return;
        }
        // The first refusal is the one reported; a later one of the same
        // stopped connection keeps it.
        self.observers.refused.get_or_insert((code, message));
        self.refuse_bootstraps_now();
        self.publish_statuses();
    }

    /// Fail every parked Bootstrap with the refusal that stopped the connection.
    fn refuse_bootstraps_now(&mut self) {
        let Some((code, message)) = self.observers.refused.clone() else {
            return;
        };
        let parked: Vec<String> = self
            .observers
            .registrations
            .values_mut()
            .flat_map(|registration| std::mem::take(&mut registration.waiters))
            .map(|waiter| waiter.request_id)
            .collect();
        for request_id in parked {
            self.fail(
                request_id,
                message.clone(),
                json!({"code": code, "message": message}),
            );
        }
    }

    /// A new `connect`: Bootstrap waits for it again.
    pub(super) fn connection_restored(&mut self) {
        if self.observers.refused.take().is_some() {
            self.publish_statuses();
        }
    }

    /// One committed state of an identity's load: the waiters of that run
    /// settle whatever the status already shows, older runs' waiters are
    /// superseded, and the status never moves backwards.
    pub(super) fn observe_run(&mut self, state: BootstrapState) {
        let Some(registration) = self.observers.registrations.get_mut(&state.subscription_id)
        else {
            return;
        };
        if registration.stream != state.stream {
            return;
        }
        let outcome = match state.state {
            BootstrapPhase::Complete => Some(Ok(())),
            BootstrapPhase::Failed => Some(Err(match &state.error {
                // A failed run always carries its stored failure; the ledger
                // refuses any other pairing.
                Some(error) => (error.code.clone(), error.message.clone()),
                None => (
                    "bootstrap.failed".to_string(),
                    format!("the bootstrap of {} failed", state.stream),
                ),
            })),
            _ => None,
        };
        let mut settled = vec![];
        let mut superseded = vec![];
        registration.waiters.retain(|waiter| {
            if waiter.run < state.run {
                superseded.push(waiter.request_id.clone());
                false
            } else if waiter.run == state.run && outcome.is_some() {
                settled.push(waiter.request_id.clone());
                false
            } else {
                true
            }
        });
        let newer = registration.run.as_ref().is_none_or(|known| {
            state.run > known.run
                || (state.run == known.run && rank(state.state) >= rank(known.state))
        });
        if newer {
            registration.run = Some(state);
        }
        for request_id in settled {
            match &outcome {
                Some(Ok(())) => self.complete(request_id, Ok(Value::Null)),
                Some(Err((code, message))) => self.fail(
                    request_id,
                    message.clone(),
                    json!({"code": code, "message": message}),
                ),
                None => {}
            }
        }
        for request_id in superseded {
            self.fail(request_id, SUPERSEDED, json!({"code": SUPERSEDED}));
        }
    }

    /// A callback may edit Streams through transaction commands. Reconcile
    /// observer ownership after its commit from durable subscription identity,
    /// including remove-and-recreate under the same name.
    pub(super) fn reconcile_registrations(&mut self) {
        let registrations: Vec<(u64, String)> = self
            .observers
            .registrations
            .iter()
            .map(|(id, registration)| (*id, registration.stream.clone()))
            .collect();
        for (id, stream) in registrations {
            match self.client.subscription_state(&stream) {
                Ok(Some(state)) if state.subscription_id == id => {
                    if let Some(registration) = self.observers.registrations.get_mut(&id) {
                        registration.ready = state.starting_cursor.is_some();
                    }
                    if let Ok(run) = self.client.bootstrap_state(&stream, id) {
                        self.observe_run(run);
                    }
                }
                Ok(_) => {
                    self.close_registration(id, crate::SUBSCRIPTION_CLOSED);
                }
                Err(error) => self.error(error.to_string()),
            }
        }
    }

    /// The replica was replaced: every identity belongs to the file left
    /// behind, so every registration closes the way a removal does, and no
    /// acknowledgement belongs to an identity that still exists.
    pub(super) fn rebuilt_observers(&mut self) {
        let ids: Vec<u64> = self.observers.registrations.keys().copied().collect();
        for id in ids {
            self.close_registration(id, crate::SUBSCRIPTION_CLOSED);
        }
        self.observers.acknowledged = None;
    }

    /// Close one identity: its waiters fail with `code`, and its observer
    /// publishes its terminal snapshot.
    fn close_registration(&mut self, id: u64, code: &str) {
        let Some(registration) = self.observers.registrations.remove(&id) else {
            return;
        };
        for waiter in &registration.waiters {
            self.fail(waiter.request_id.clone(), code, json!({ "code": code }));
        }
        if let Some(observer_id) = &registration.observer {
            let mut snapshot = registration.snapshot(id, registration.status("stopped", None));
            snapshot["closed"] = json!(true);
            self.events.push(Event::ObserverChanged {
                observer_id: observer_id.clone(),
                snapshot,
            });
        }
    }

    /// The `connection` of a live registration of `stream`.
    fn connection_status(&self, _stream: &str) -> &'static str {
        match &self.connection {
            None => "offline",
            Some(c) if c.paused => "offline",
            Some(_) if !self.sync_live => "connecting",
            Some(_) if self.sync_catching_up => "catching-up",
            Some(_) => "live",
        }
    }

    /// Publish every subscription status that changed. Memory only: it runs
    /// after an effect result is admitted as well as after a unit.
    pub(super) fn publish_statuses(&mut self) {
        let mut changed = vec![];
        for (id, registration) in &self.observers.registrations {
            let Some(observer_id) = &registration.observer else {
                continue;
            };
            let status = registration.status(
                self.connection_status(&registration.stream),
                self.observers.refused.as_ref(),
            );
            if registration.published.as_ref() != Some(&status) {
                changed.push((*id, observer_id.clone(), status));
            }
        }
        for (id, observer_id, status) in changed {
            let Some(registration) = self.observers.registrations.get_mut(&id) else {
                continue;
            };
            registration.published = Some(status.clone());
            let snapshot = registration.snapshot(id, status);
            self.events.push(Event::ObserverChanged {
                observer_id,
                snapshot,
            });
        }
    }

    /// Publish what the unit changed: re-run the watches after a commit, then
    /// every status and watch result that differs from the last published.
    pub(super) fn publish(&mut self) {
        let _span = tracing::info_span!(target: "axton::client", "watch.publish", watches = self.observers.watches.len() as u64).entered();
        // Every publication path shares the commit mark. Unsent observers
        // must consume it before Model watches clear it.
        self.publish_unsent();
        if self.transaction.is_none() {
            // Client commit hooks accumulate all successful commits, including
            // several commits in a single worker turn and test-seam writes.
            let changes = std::mem::take(&mut self.client.model_changes);
            let committed = self.observers.stale || !changes.models.is_empty();
            self.observers.stale = false;
            let ids: Vec<u64> = self.observers.watches.keys().copied().collect();
            for id in ids {
                let Some(watch) = self.observers.watches.get(&id) else {
                    continue;
                };
                if watch.generation == self.client.generation() {
                    continue;
                }
                let change = changes.models.get(&watch.model);
                if change.is_none() && !(watch.retry_full && committed) {
                    continue;
                }
                let keys = if watch.retry_full {
                    None
                } else if let Some(ModelChange::Keys(keys)) = change {
                    Some(keys.values().cloned().collect::<Vec<_>>())
                } else {
                    None
                };
                let model = self
                    .client
                    .schema
                    .model(&watch.model)
                    .expect("registered watch model")
                    .clone();
                let _span = tracing::info_span!(target: "axton::client", "watch.query", observerId = id, model = %watch.model).entered();
                let rows = {
                    let _read =
                        tracing::info_span!(target: "axton::client", "watch.read").entered();
                    match &keys {
                        Some(keys) => self.client.query_keys(&watch.model, &watch.filter, keys),
                        None => self.client.query(&watch.model, &watch.filter),
                    }
                    .map_err(|e| e.to_string())
                };
                match rows {
                    Ok(rows) => {
                        let converted = (|| {
                            let _convert =
                                tracing::info_span!(target: "axton::client", "watch.convert")
                                    .entered();
                            match &keys {
                                None => Ok::<_, String>((Some(Value::Array(rows)), vec![])),
                                Some(keys) => {
                                    let mut matching = rows
                                        .into_iter()
                                        .map(|row| {
                                            let identity = Value::Object(
                                                model
                                                    .identity
                                                    .iter()
                                                    .map(|field| {
                                                        (field.clone(), row[field].clone())
                                                    })
                                                    .collect(),
                                            );
                                            axton_core::canonical_json(&identity)
                                                .map(|key| (key, row))
                                                .map_err(|e| e.to_string())
                                        })
                                        .collect::<std::result::Result<BTreeMap<_, _>, _>>()?;
                                    let updates = keys
                                        .iter()
                                        .map(|key| {
                                            key.encoded_identity()
                                                .map(|identity| {
                                                    (
                                                        key.identity.clone(),
                                                        matching.remove(&identity),
                                                    )
                                                })
                                                .map_err(|e| e.to_string())
                                        })
                                        .collect::<std::result::Result<Vec<_>, _>>()?;
                                    Ok((None, updates))
                                }
                            }
                        })();
                        let (full, updates) = match converted {
                            Ok(result) => result,
                            Err(error) => {
                                self.observers.watches.get_mut(&id).unwrap().retry_full = true;
                                self.error(error);
                                continue;
                            }
                        };
                        if let Some(watch) = self.observers.watches.get_mut(&id) {
                            if let Some(rows) = full {
                                watch.replace(rows);
                            } else {
                                watch.update_keys(&model, updates);
                            }
                            watch.generation = self.client.generation();
                            watch.retry_full = false;
                        }
                    }
                    Err(error) => {
                        self.observers.watches.get_mut(&id).unwrap().retry_full = true;
                        self.error(error);
                    }
                }
            }
        }
        self.rerun_sql_watches();
        self.publish_statuses();
        let mut snapshots = vec![];
        for (id, watch) in &mut self.observers.watches {
            if !watch.published {
                watch.published = true;
                let snapshot = {
                    let _snapshot = tracing::info_span!(target: "axton::client", "watch.snapshot", observerId = id).entered();
                    if watch.delta_delivery {
                        let base_version = watch.version;
                        watch.version += 1;
                        match watch.splices.replace(vec![]) {
                            Some(splices) => json!({"kind":"watch","protocol":"splice-v1",
                                "baseVersion":base_version,"version":watch.version,"splices":splices}),
                            None => json!({"kind":"watch","protocol":"splice-v1",
                                "version":watch.version,"rows":watch.rows}),
                        }
                    } else {
                        json!({"kind": "watch", "rows": watch.rows})
                    }
                };
                snapshots.push(Event::ObserverChanged {
                    observer_id: id.to_string(),
                    snapshot,
                });
            }
        }
        self.events.extend(snapshots);
        self.publish_sql_watches();
    }

    // --- Watches -----------------------------------------------------------

    /// `watch {model, spec: {filter?}}`: run the query now and publish its
    /// rows after the task's completion.
    pub(super) fn watch(
        &mut self,
        model: &str,
        spec: Option<&WatchSpec>,
    ) -> std::result::Result<Value, String> {
        let delta_delivery = match spec.and_then(|spec| spec.delivery.as_deref()) {
            None => false,
            Some("splice-v1") => true,
            Some(_) => return Err("unsupported watch delivery".into()),
        };
        let filter = spec
            .and_then(|spec| spec.filter.clone())
            .filter(|filter| !filter.is_null())
            .unwrap_or_else(|| json!({}));
        let rows = self
            .client
            .query(model, &filter)
            .map_err(|e| e.to_string())?;
        let rows = serde_json::to_value(rows).map_err(|e| e.to_string())?;
        let id = self.issue()?;
        self.observers.watches.insert(
            id,
            Watch {
                model: model.to_string(),
                filter,
                rows,
                published: false,
                generation: self.client.generation(),
                retry_full: false,
                delta_delivery,
                version: 0,
                splices: None,
            },
        );
        Ok(json!({"observerId": id.to_string()}))
    }
    /// A receiver that cannot apply a patch asks for a newer full cache result.
    /// Normal publication consumes pending committed changes before sending it.
    pub(super) fn watch_snapshot(
        &mut self,
        observer_id: &str,
    ) -> std::result::Result<Value, String> {
        let watch = observer_id
            .parse::<u64>()
            .ok()
            .and_then(|id| self.observers.watches.get_mut(&id))
            .ok_or_else(|| "unknown Model watch".to_string())?;
        watch.splices = None;
        watch.published = false;
        Ok(Value::Null)
    }
    /// `unwatch {observerId}`: nothing more is published for it.
    pub(super) fn unwatch(&mut self, observer_id: &str) -> std::result::Result<Value, String> {
        if let Ok(id) = observer_id.parse::<u64>()
            && self.observers.watches.remove(&id).is_none()
        {
            self.unwatch_sql(id);
        }
        Ok(Value::Null)
    }

    /// Close: every waiter fails `client_closed`, every subscription stops
    /// and every watch ends, each with its terminal snapshot. The durable
    /// loads are untouched.
    pub(super) fn close_observers(&mut self) {
        for (id, registration) in std::mem::take(&mut self.observers.registrations) {
            for waiter in &registration.waiters {
                self.fail(
                    waiter.request_id.clone(),
                    CLIENT_CLOSED,
                    json!({ "code": CLIENT_CLOSED }),
                );
            }
            if let Some(observer_id) = &registration.observer {
                let mut snapshot = registration.snapshot(id, registration.status("stopped", None));
                snapshot["closed"] = json!(true);
                self.events.push(Event::ObserverChanged {
                    observer_id: observer_id.clone(),
                    snapshot,
                });
            }
        }
        for (id, watch) in std::mem::take(&mut self.observers.watches) {
            self.events.push(Event::ObserverChanged {
                observer_id: id.to_string(),
                snapshot: if watch.delta_delivery {
                    json!({"kind":"watch","closed":true})
                } else {
                    json!({"kind": "watch", "rows": watch.rows, "closed": true})
                },
            });
        }
        self.close_sql_watches();
        self.observers.acknowledged = None;
    }
}
