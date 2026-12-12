@testable import Axton
import Foundation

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

/// Fail instead of hanging: run `body` with a deadline.
func within<T: Sendable>(
  _ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: T?.self) { group in
    group.addTask { try await body() }
    group.addTask {
      try await Task.sleep(for: .seconds(seconds))
      return nil
    }
    guard let first = try await group.next(), let value = first else {
      group.cancelAll()
      throw Timeout(what: what)
    }
    group.cancelAll()
    return value
  }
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
