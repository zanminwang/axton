# Runtime

## 1. Introduction and Goals

ClientRuntime owns task admission, transactions, prerequisites, connection lifecycles, direct reads and observers. It drives the handshake, Uplink and finite delivery effects. Priority close cancels parked remote tasks and releases the actor without waiting for a network response; post-close results cannot install Models. SDKs submit tasks and carry effects rather than making retry or coverage decisions. A refusal stops the connection instead of retrying, wherever it first comes back, on a lane or on a direct Query or Fetch ([refusal.rs](../../../../crates/client/src/sync/refusal.rs)): an admission refusal, a 403 `store.binding` or `stream.forbidden`, or a 426 `protocol.unsupported`, none of which a retry with the same Store, credential and build can change. It is classified by the failure's `status` and structured `code` (the effect error's `code`, the answer body's `code` as the host read it), never by message text. It is reported once per connection (the actor drops a second report and stops the lanes' control when a direct call was refused first). Until the next `connect` it fails every parked and new Bootstrap task with its code - for a complete run too, whose status shows `failed` with it while its rows stay - fails the direct calls in flight and the reads waiting for the Store's first commit; the durable run is untouched and queued Mutations are sent after that `connect`. Every other failure, an application's own 403, a proxy's 403 without a code and a refused credential refresh included, is retried with backoff and Bootstrap keeps waiting. Retry delays grow from a base to a 30 s ceiling and are drawn from the upper half of it, seeded from the runtime's entropy, so clients that failed together do not retry together; until a retry timer fires nothing sends the failed push again, whatever commits meanwhile. A push answered `503 {code: "transaction.contention"}` (the server ran out of its own retries on a transaction conflict) is the one transient answer handled on its own: the connection stays, and the same frozen Batch is sent again after the push's own delay (1 s doubling to 30 s, jittered), reset by the next acknowledgement. The Batch is durable, so it is still queued after a restart, and later acts wait behind it as Batch order requires ([backoff.rs](../../../../crates/sqlite/tests/downlink/backoff.rs)). [refusal_matrix.rs](../../../../bindings/common/tests/refusal_matrix.rs) checks every refusal against every place it can arrive. A client refuses to open a Store whose Stream spells a UUID in uppercase (`check_stream_case`): the server compares Streams exactly.

Settlement needs no request of its own: an accepted receipt raises the delivery head and the Stream brings the evidence. A Store whose context changed drops staging of the old context; already dispatched Store work retains its authority admission and reports completion before the next apply is scheduled. After a reset (a new Store ID) the worker reconnects. After an upgrade (the same Store ID in a new materialization) it drops pulls and applies of the old context and schedules from the committed positions without a second handshake; a push in flight still acknowledges, and a Query or Fetch response from the previous context is returned and not installed. Stored reads wait only for the first handshake.

Every publication path refreshes retained pending, failure and refusal observers before consuming the commit mark for Model watches. Application tasks and Store worker commits use this same boundary; listeners receive changed committed snapshots without polling.

Ordinary Model watches retain an identity-ordered result cache. Exact committed
Model keys refresh only their own rows; metadata and unrelated Models do no
business-data reads. Bulk/unknown changes and failed reads retain a full-refresh
fallback. Negotiated observers record ordered splices while updating that cache,
so later publication copies only changed rows across the
[client bridge](../protocols/client-bridge.md). Legacy callers still receive full
results. `watchSql` continues to requery by its SQLite dependency tables.

An open application transaction has exclusive scheduling of its continuation
commands until its callback returns and commits or rolls back. Ordinary tasks,
including reads through the committed SQLite reader, wait outside that
transaction. A slow callback can therefore delay local reads even though WAL
would permit reading the previous committed state. This is runtime scheduling,
not a server Store progress lock. The
[transaction regression](../../../../crates/sqlite/tests/runtime_transactions.rs)
`a_callback_transaction_owns_the_writer_until_its_result_commits` records the
current behavior; allowing independent committed reads during the callback would
require a separate scheduling change and coverage for observer and close ordering.

## 5. Building Block View

[Implementation](../../../../crates/client/src/runtime/mod.rs) owns this component. [The sync protocol](../protocols/wire.md) owns shared context, delivery and settlement rules.
