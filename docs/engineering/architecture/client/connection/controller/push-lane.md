# Push lane

## 1. Introduction and Goals

Uplink selects ready work, freezes one immutable Batch and retries those exact bytes until execution acknowledgment commits. Server members have independent outcomes. Acknowledged acceptance is retained while authority obligations settle; sending another request cannot replace saved intent or manufacture completion.

A failed request, handshake or Store job holds the next push until the retry
timer fires and the client reconnects. A socket failure alone does not: the
HTTP handshake had succeeded, so queued Mutations still go out while the socket
is refused. The [backoff regressions](../../../../../../crates/sqlite/tests/downlink/backoff.rs)
cover both, including a socket refused before the Store finished the
handshake's work.

## 5. Building Block View

[Implementation](../../../../../../crates/client/src/sync/uplink.rs) owns this component. [The sync protocol](../../../protocols/wire.md) owns shared context, delivery and settlement rules.
