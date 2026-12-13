import Synchronization

/// A value the runtime keeps current: the committed value when iteration
/// starts, then each different value after a local commit.
///
/// Every iterator registers its own observer in Rust when first awaited and
/// removes it when the iterator is dropped or its task is cancelled. Each
/// element is a complete value, so a slow consumer skips to the newest one.
/// The sequence throws if the observer cannot start, and ends when the
/// client closes.
public struct Watch<Element: Sendable>: AsyncSequence, Sendable {
  public typealias Failure = any Error

  let bridge: Bridge
  let command: Record
  /// Start one iterator's observer: submit `command` with that iterator's
  /// own decoder state, delivering into its sink.
  let start: @Sendable (isolated Bridge, Record, WatchSink<Element>) -> Void

  init<D: SnapshotDecoder>(bridge: Bridge, command: Record, decoder: D) where D.Element == Element {
    self.bridge = bridge
    self.command = command
    // The decoder is a value: every iterator starts from its own copy, so
    // each has a private cache (design §4.4).
    start = { bridge, command, sink in
      bridge.observe(command, Observation(decoder: decoder, sink: sink))
    }
  }

  /// A watch whose iterators `start` themselves on the bridge.
  init(bridge: Bridge, start: @escaping @Sendable (isolated Bridge, WatchSink<Element>) -> Void) {
    self.bridge = bridge
    command = [:]
    self.start = { bridge, _, sink in start(bridge, sink) }
  }

  public struct AsyncIterator: AsyncIteratorProtocol {
    let state: WatchIteration<Element>

    public mutating func next(
      isolation actor: isolated (any Actor)? = #isolation
    ) async throws(any Error) -> Element? {
      try await state.next()
    }

    public mutating func next() async throws -> Element? {
      try await state.next()
    }
  }

  public func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(state: WatchIteration(bridge: bridge, command: command, start: start))
  }
}

/// One iterator of a `Watch`: it owns the sink its observer delivers into and
/// holds the bridge strongly. Dropping it cancels the observer.
final class WatchIteration<Element: Sendable>: Sendable {
  private let bridge: Bridge
  private let command: Record
  private let start: @Sendable (isolated Bridge, Record, WatchSink<Element>) -> Void
  private let sink = WatchSink<Element>()
  private let started = Mutex(false)

  init(
    bridge: Bridge, command: Record,
    start: @escaping @Sendable (isolated Bridge, Record, WatchSink<Element>) -> Void
  ) {
    self.bridge = bridge
    self.command = command
    self.start = start
  }

  deinit {
    cancel()
  }

  func next() async throws -> Element? {
    // A call inside this client's own transaction body would wait behind it
    // (design §3.10): checked on every `next()`, not when the Watch is made.
    if bridge.insideOpenTransaction {
      throw AxtonError(.transactionActive, message: AxtonError.Code.transactionActive.rawValue)
    }
    let first = started.withLock { started in
      defer { started = true }
      return !started
    }
    if first {
      // Cancelled before it ever started: register nothing.
      if Task.isCancelled {
        _ = sink.cancel()
        return nil
      }
      let (start, command, sink) = (start, command, sink)
      await bridge.run { bridge in start(bridge, command, sink) }
    }
    return try await withTaskCancellationHandler {
      try await sink.next()
    } onCancel: {
      cancel()
    }
  }

  /// End this iterator and remove its observer in Rust.
  func cancel() {
    guard let observerId = sink.cancel() else { return }
    let bridge = bridge
    Task.detached { await bridge.unwatch(observerId) }
  }
}

extension Bridge {
  /// Run `body` on the bridge.
  func run(_ body: @Sendable (isolated Bridge) -> Void) {
    body(self)
  }
}

/// Where one iterator's elements wait. Only the newest undelivered element is
/// kept (back-pressure: a slow consumer skips to the newest value). Once
/// ended, cancelled or failed, it delivers nothing more.
final class WatchSink<Element: Sendable>: Sendable {
  private struct State {
    var pending: Element?
    var error: (any Error)?
    var ended = false
    var cancelled = false
    var registered = false
    var observerId: String?
    var waiter: CheckedContinuation<Element?, any Error>?
  }

  private let state = Mutex(State())

  /// The runtime named this sink's observer; `false` when the iterator went
  /// away first, and then the observer must be removed at once.
  func registered(_ observerId: String) -> Bool {
    state.withLock { state in
      guard !state.cancelled, !state.ended else { return false }
      state.registered = true
      state.observerId = observerId
      return true
    }
  }

  /// A new element replaces any the consumer has not taken.
  func yield(_ element: Element) {
    let waiter = state.withLock { state -> CheckedContinuation<Element?, any Error>? in
      guard !state.ended, !state.cancelled else { return nil }
      if let waiter = state.waiter.take() { return waiter }
      state.pending = element
      return nil
    }
    waiter?.resume(returning: element)
  }

  /// The observer could not start or broke: the next `next()` throws, once.
  /// A registration refused because the client closed ends it instead.
  func fail(_ error: any Error) {
    if let error = error as? AxtonError, error.code == .clientClosed {
      end()
      return
    }
    let waiter = state.withLock { state -> CheckedContinuation<Element?, any Error>? in
      guard !state.ended, !state.cancelled else { return nil }
      state.ended = true
      state.pending = nil
      state.observerId = nil
      guard let waiter = state.waiter.take() else {
        state.error = error
        return nil
      }
      return waiter
    }
    waiter?.resume(throwing: error)
  }

  /// The client closed: iteration ends without an error, and an element the
  /// consumer has not taken is dropped, so nothing is delivered after close.
  func end() {
    let waiter = state.withLock { state -> CheckedContinuation<Element?, any Error>? in
      state.ended = true
      state.pending = nil
      state.observerId = nil
      return state.waiter.take()
    }
    waiter?.resume(returning: nil)
  }

  /// The iterator went away or its task was cancelled. Answers the observer
  /// to remove in Rust, if it was registered and not yet removed.
  func cancel() -> String? {
    let (waiter, observerId) = state.withLock {
      state -> (CheckedContinuation<Element?, any Error>?, String?) in
      state.cancelled = true
      state.pending = nil
      defer { state.observerId = nil }
      return (state.waiter.take(), state.observerId)
    }
    waiter?.resume(returning: nil)
    return observerId
  }

  /// The newest element, waiting for one if none is there.
  func next() async throws -> Element? {
    try await withCheckedThrowingContinuation { continuation in
      let ready = state.withLock { state -> Result<Element?, any Error>? in
        if let error = state.error.take() { return .failure(error) }
        if state.cancelled || state.ended { return .success(nil) }
        if let pending = state.pending.take() { return .success(pending) }
        state.waiter = continuation
        return nil
      }
      if let ready { continuation.resume(with: ready) }
    }
  }
}

// MARK: Observers on the bridge

/// What the bridge does after a snapshot.
enum ObserverAction {
  case kept
  /// A patch did not apply: ask the runtime once for a full result.
  case resnapshot
  /// The observer broke; it is removed.
  case failed
}

/// One registered observer as the bridge holds it: its decoder state and
/// its sink. A value, mutated only by `Bridge`'s dispatch.
protocol ObserverRoute: Sendable {
  mutating func receive(_ snapshot: Record, report: (ClientReport) -> Void) -> ObserverAction
  func registered(_ observerId: String) -> Bool
  func fail(_ error: any Error)
  func end()
}

struct Observation<Decoder: SnapshotDecoder>: ObserverRoute {
  var decoder: Decoder
  let sink: WatchSink<Decoder.Element>

  mutating func receive(_ snapshot: Record, report: (ClientReport) -> Void) -> ObserverAction {
    switch decoder.decode(snapshot, report: report) {
    case .element(let element):
      sink.yield(element)
      return .kept
    case .nothing:
      return .kept
    case .resnapshot:
      return .resnapshot
    case .failure(let error):
      sink.fail(error)
      return .failed
    }
  }

  func registered(_ observerId: String) -> Bool { sink.registered(observerId) }
  func fail(_ error: any Error) { sink.fail(error) }
  func end() { sink.end() }
}

enum Decoded<Element> {
  case element(Element)
  case nothing
  case resnapshot
  case failure(any Error)
}

/// Turns an observer's snapshots into elements.
protocol SnapshotDecoder: Sendable {
  associatedtype Element: Sendable
  mutating func decode(_ snapshot: Record, report: (ClientReport) -> Void) -> Decoded<Element>
}

/// A Model watch with `"delivery": "splice-v1"` (design §4.4): a private
/// array of every row's record and decoded value. Each splice is applied to
/// it and only inserted rows are decoded. A row that does not decode is
/// reported once and holds back delivery while the array contains it.
struct ModelRows<Row: Sendable>: SnapshotDecoder {
  struct Slot: Sendable {
    let record: Record
    let value: Row?
  }

  let model: String
  let decode: @Sendable (Record) throws -> Row
  private(set) var rows: [Slot] = []
  private(set) var version: Int?
  /// A full result was asked for; patches are ignored until it arrives.
  private(set) var recovering = false

  init(model: String, decode: @escaping @Sendable (Record) throws -> Row) {
    self.model = model
    self.decode = decode
  }

  private struct Invalid: Error {}

  mutating func decode(_ snapshot: Record, report: (ClientReport) -> Void) -> Decoded<[Row]> {
    if recovering && snapshot["rows"] == nil { return .nothing }
    let next: [Slot]
    let nextVersion: Int?
    do {
      (next, nextVersion) = try apply(snapshot, report: report)
    } catch {
      // A patch that does not fit this cache: ask once for a full result
      // and deliver nothing until it arrives.
      if recovering { return .nothing }
      recovering = true
      return .resnapshot
    }
    rows = next
    version = nextVersion
    recovering = false
    var values: [Row] = []
    values.reserveCapacity(next.count)
    for slot in next {
      guard let value = slot.value else { return .nothing }
      values.append(value)
    }
    return .element(values)
  }

  /// The array after `snapshot`, validated as the Dart receiver does
  /// (`model_watch.dart`), without touching the current one.
  private func apply(_ snapshot: Record, report: (ClientReport) -> Void) throws -> ([Slot], Int?) {
    guard snapshot["kind"] == .string("watch") else { throw Invalid() }
    guard let wire = snapshot["protocol"] else {
      if snapshot["splices"] != nil || snapshot["version"] != nil || snapshot["baseVersion"] != nil {
        throw Invalid()
      }
      return (try full(snapshot["rows"], report: report), nil)
    }
    guard wire == .string("splice-v1"), let next = Self.counter(snapshot["version"], minimum: 1)
    else { throw Invalid() }
    if let rows = snapshot["rows"] {
      if snapshot["splices"] != nil || snapshot["baseVersion"] != nil { throw Invalid() }
      if let version, next <= version { throw Invalid() }
      return (try full(rows, report: report), next)
    }
    guard let version, let base = Self.counter(snapshot["baseVersion"], minimum: 1), base == version,
      next == base + 1, case .array(let splices) = snapshot["splices"]
    else { throw Invalid() }
    var slots = rows
    for splice in splices {
      guard let index = Self.counter(splice["index"], minimum: 0),
        let deleteCount = Self.counter(splice["deleteCount"], minimum: 0),
        index <= slots.count, deleteCount <= slots.count - index
      else { throw Invalid() }
      let inserted = try records(splice["rows"]).map { decodeSlot($0, report: report) }
      slots.replaceSubrange(index..<(index + deleteCount), with: inserted)
    }
    return (slots, next)
  }

  /// A full result: rows whose record is unchanged keep their decoded value
  /// (or their failure, reported already); the rest are decoded.
  private func full(_ value: JSONValue?, report: (ClientReport) -> Void) throws -> [Slot] {
    let records = try records(value)
    var known: [Record: Row?] = [:]
    for slot in rows where known[slot.record] == nil { known[slot.record] = .some(slot.value) }
    return records.map { record in
      if let value = known[record] { return Slot(record: record, value: value) }
      return decodeSlot(record, report: report)
    }
  }

  private func decodeSlot(_ record: Record, report: (ClientReport) -> Void) -> Slot {
    do {
      return Slot(record: record, value: try decode(record))
    } catch {
      report(.invalidRow(model: model, row: record, error: error))
      return Slot(record: record, value: nil)
    }
  }

  private func records(_ value: JSONValue?) throws -> [Record] {
    guard case .array(let rows) = value else { throw Invalid() }
    return try rows.map { row in
      guard case .object(let record) = row else { throw Invalid() }
      return record
    }
  }

  /// A non-negative safe integer at least `minimum`, as the core writes them.
  static func counter(_ value: JSONValue?, minimum: Int) -> Int? {
    guard case .int(let number) = value, number >= minimum, number <= 9_007_199_254_740_991 else {
      return nil
    }
    return number
  }
}

/// A `watchSql` observer: each snapshot carries every row.
struct SQLRows: SnapshotDecoder {
  mutating func decode(_ snapshot: Record, report: (ClientReport) -> Void) -> Decoded<[Record]> {
    guard case .array(let rows) = snapshot["rows"] else {
      return .failure(AxtonError(.invalidRecord, message: "invalid SQL watch snapshot"))
    }
    var records: [Record] = []
    for row in rows {
      guard case .object(let record) = row else {
        return .failure(AxtonError(.invalidRecord, message: "invalid SQL watch row"))
      }
      records.append(record)
    }
    return .element(records)
  }
}

/// An `unsentWatch` observer: `{kind, items}` or `{kind: "pending", count}`.
struct UnsentSnapshot<Element: Sendable>: SnapshotDecoder {
  let decode: @Sendable (Record) throws -> Element

  mutating func decode(_ snapshot: Record, report: (ClientReport) -> Void) -> Decoded<Element> {
    do {
      return .element(try decode(snapshot))
    } catch {
      return .failure(error)
    }
  }
}

// MARK: Client

extension Client {
  /// The rows of `model` matching the equality `filter`, kept current.
  public func watch<Row: Sendable>(
    _ model: String,
    where filter: Record = [:],
    decode: @escaping @Sendable (Record) throws -> Row
  ) -> Watch<[Row]> {
    Watch(
      bridge: bridge,
      command: [
        "kind": .string("watch"), "model": .string(model),
        "spec": .object(["filter": .object(filter), "delivery": .string("splice-v1")]),
      ],
      decoder: ModelRows(model: model, decode: decode))
  }

  /// `readSQL`, kept current: re-run after a commit that writes a table it reads.
  public func watchSQL(_ sql: String, parameters: [JSONValue] = []) -> Watch<[Record]> {
    Watch(
      bridge: bridge,
      command: ["kind": .string("watchSql"), "sql": .string(sql), "parameters": .array(parameters)],
      decoder: SQLRows())
  }

  func watchUnsent<Element: Sendable>(
    _ view: String, decode: @escaping @Sendable (Record) throws -> Element
  ) -> Watch<Element> {
    Watch(
      bridge: bridge, command: ["kind": .string("unsentWatch"), "view": .string(view)],
      decoder: UnsentSnapshot(decode: decode))
  }
}

extension LiveModel {
  /// The matching records now, then after each commit that changes them.
  public func watch(where filter: M.ModelFilter? = nil) -> Watch<[M]> {
    client.watch(M.modelName, where: filter?.record ?? [:]) { try M(record: $0) }
  }

  /// `watch(where:)` as an object a SwiftUI view reads.
  @MainActor
  public func live(where filter: M.ModelFilter? = nil) -> LiveQuery<M> {
    LiveQuery(watch(where: filter))
  }
}
