@testable import Axton
import Foundation
import Synchronization

/// The repository's `fixtures/schemas/entry.json` (Model `Entry`: `id`,
/// `text`, nullable `note`) with the Mutation `PutEntry`, which creates an
/// Entry, and the Query `Lookup`, as the Rust runtime tests use them.
let entrySchema: Schema = {
  let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  let text = try! String(
    contentsOf: root.appendingPathComponent("fixtures/schemas/entry.json"), encoding: .utf8)
  guard case .object(var schema) = try! JSONValue.parse(text) else { fatalError("entry.json") }
  schema["actions"] = try! JSONValue.parse(
    #"""
    [{"name":"PutEntry","version":1,"outputs":[],
      "inputs":[{"kind":"model","name":"entry","model":"Entry","operation":"create","cardinality":"single"}]},
     {"name":"Lookup","version":1,"kind":"query","inputs":[],"outputs":[]}]
    """#)
  return Schema(json: try! JSONValue.object(schema).encoded())
}()

/// A generated-style Model for `Entry`, written by hand as AXTON-28 would emit it.
struct Entry: Model, Identifiable {
  static let modelName = "Entry"
  static let modelVersion = 1
  typealias ModelFilter = EntryFilter
  typealias ModelOrder = EntryOrder

  var id: String
  var text: String
  var note: String?

  init(id: String, text: String, note: String? = nil) {
    self.id = id
    self.text = text
    self.note = note
  }

  init(record: Record) throws {
    id = try record.value("id")
    text = try record.value("text")
    note = try record.value("note")
  }

  var record: Record { ["id": id.jsonValue, "text": text.jsonValue, "note": note.jsonValue] }
  var identity: EntryIdentity { EntryIdentity(id: id) }
}

struct EntryIdentity: RecordCodable, Hashable {
  var id: String
  init(id: String) { self.id = id }
  init(record: Record) throws { id = try record.value("id") }
  var record: Record { ["id": id.jsonValue] }
}

struct EntryFilter: RecordFilter {
  var text: String?
  var note: FieldValue<String> = .omitted
  var record: Record {
    var record: Record = [:]
    if let text { record["text"] = text.jsonValue }
    record["note"] = note.wireValue
    return record
  }
}

struct EntryOrder: RecordOrder {
  var field: String
  var descending = false
  var record: Record {
    ["field": .string(field), "direction": .string(descending ? "descending" : "ascending")]
  }
}

extension Client {
  /// `PutEntry`: create one Entry.
  func put(_ entry: Entry) async throws -> Call<Void> {
    try await submitMutation("PutEntry", version: 1, arguments: ["entry": entry.jsonValue]) { _ in }
  }
}

/// Fix the process-wide lock directory once. `swift test` runs every test
/// target in one process; `AxtonMobileTests` uses the same path.
let applicationData: Void = {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("axton-swift-tests-\(getpid())/application")
  try! Client.configureApplicationData(at: directory)
}()

/// A fresh directory for one test's Store files; `remove()` it at the end.
struct TemporaryDirectory {
  let url: URL

  init() throws {
    _ = applicationData
    url = FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  func file(_ name: String = "store.db") -> URL { url.appendingPathComponent(name) }

  func remove() { try? FileManager.default.removeItem(at: url) }
}

/// Open, retrying while a released client's runtime still holds the file.
func openWhenReleased(_ file: URL) async throws -> Client {
  try await within(10, "open \(file.lastPathComponent)") {
    while true {
      do {
        return try await Client.open(at: file, schema: entrySchema, stream: "User:a")
      } catch let error as AxtonError where error.code == .storeInUse {
        try await Task.sleep(for: .milliseconds(2))
      }
    }
  }
}

/// Fail instead of hanging: run `body` with a deadline. On timeout `body`
/// is cancelled and left behind, so even an await that ignores cancellation
/// (a `Task`'s value, a continuation nobody resumes) fails here rather than
/// hanging the run.
func within<T: Sendable>(
  _ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
  let outcome = Once<T>()
  let work = Task { outcome.settle(await Result { try await body() }) }
  let timer = Task {
    try? await Task.sleep(for: .seconds(seconds))
    if outcome.settle(.failure(Timeout(what: what))) { work.cancel() }
  }
  defer { timer.cancel() }
  return try await withTaskCancellationHandler {
    try await outcome.value()
  } onCancel: {
    work.cancel()
  }
}

/// A result settled once, by whichever side gets there first.
private final class Once<T: Sendable>: Sendable {
  private let state = Mutex<(result: Result<T, any Error>?, waiter: CheckedContinuation<T, any Error>?)>(
    (nil, nil))

  @discardableResult
  func settle(_ result: Result<T, any Error>) -> Bool {
    let waiter = state.withLock { state -> CheckedContinuation<T, any Error>?? in
      guard state.result == nil else { return nil }
      state.result = result
      defer { state.waiter = nil }
      return .some(state.waiter)
    }
    guard let waiter else { return false }
    waiter?.resume(with: result)
    return true
  }

  func value() async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      let ready = state.withLock { state -> Result<T, any Error>? in
        if state.result == nil { state.waiter = continuation }
        return state.result
      }
      if let ready { continuation.resume(with: ready) }
    }
  }
}

extension Result where Failure == any Error {
  init(catching body: () async throws -> Success) async {
    do { self = .success(try await body()) } catch { self = .failure(error) }
  }
}

extension Task where Failure == Never {
  /// The task's value, failing after `seconds` instead of hanging.
  @discardableResult
  func value(within seconds: Double = 10, _ what: String) async throws -> Success {
    try await within(seconds, what) { await self.value }
  }
}

extension Task where Failure == any Error {
  /// The task's value or error, failing after `seconds` instead of hanging.
  @discardableResult
  func value(within seconds: Double = 10, _ what: String) async throws -> Success {
    try await within(seconds, what) { try await self.value }
  }

  /// The task's result, failing after `seconds` instead of hanging.
  func result(within seconds: Double = 10, _ what: String) async throws -> Result<Success, any Error> {
    try await within(seconds, what) { await self.result }
  }
}

/// The iterator's next element, failing after `seconds` instead of hanging.
func next<I: AsyncIteratorProtocol & SendableMetatype>(
  _ iterator: inout I, within seconds: Double = 10, _ what: String
) async throws -> I.Element? where I.Element: Sendable {
  let box = IteratorBox(iterator)
  defer { iterator = box.iterator }
  return try await within(seconds, what) { try await box.next() }
}

/// Carries an iterator into `within`'s task; only one caller uses it at a time.
private final class IteratorBox<I: AsyncIteratorProtocol>: @unchecked Sendable {
  var iterator: I
  init(_ iterator: I) { self.iterator = iterator }
  func next() async throws -> I.Element? { try await iterator.next() }
}

struct Timeout: Error, CustomStringConvertible {
  let what: String
  var description: String { "timed out: \(what)" }
}

/// Poll `condition` until it holds, failing after `seconds`.
func eventually(
  _ seconds: Double, _ what: String, _ condition: @Sendable () async -> Bool
) async throws {
  let deadline = ContinuousClock.now + .seconds(seconds)
  while !(await condition()) {
    guard ContinuousClock.now < deadline else { throw Timeout(what: what) }
    try await Task.sleep(for: .milliseconds(5))
  }
}

/// `entrySchema` where `Entry.note` requires `RemoteBlob(key: note)`, as the
/// Rust prerequisite tests declare it.
let prerequisiteSchema: Schema = {
  guard case .object(var schema) = try! JSONValue.parse(entrySchema.json) else { fatalError() }
  schema["prerequisites"] = try! JSONValue.parse(
    #"[{"name":"RemoteBlob","fields":[{"name":"key","type":"String"}]}]"#)
  schema["requirements"] = try! JSONValue.parse(
    #"[{"model":"Entry","field":"note","name":"RemoteBlob","arguments":{"key":"self"}}]"#)
  return Schema(json: try! JSONValue.object(schema).encoded())
}()
