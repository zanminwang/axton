// Port of integration/persistence/client/reopen.dart: the generated Swift
// client refuses a legacy Store file twice, and a fresh file keeps its local
// and queued Mutations, with the exact queued intent, across a reopen.
//
//   axton-swift-reopen PATH
import Axton
import Foundation

struct Failed: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

func check(_ value: Bool, _ message: String) throws {
  if !value { throw Failed(message) }
}

/// A wire value as a Foundation object, for deterministic serialization.
func foundation(_ value: JSONValue) -> Any {
  switch value {
  case .null: NSNull()
  case .bool(let value): value
  case .int(let value): value
  case .double(let value): value
  case .string(let value): value
  case .array(let values): values.map(foundation)
  case .object(let fields): fields.mapValues(foundation)
  }
}

/// The rows as JSON text with sorted keys: equal rows give equal bytes.
func canonical(_ rows: [Record]) throws -> String {
  String(
    decoding: try JSONSerialization.data(
      withJSONObject: rows.map { foundation(.object($0)) }, options: [.sortedKeys, .fragmentsAllowed]),
    as: UTF8.self)
}

let queuedIntents =
  "SELECT q.*, d.descriptor AS retained_descriptor, o.* FROM axton_mutation_queue q JOIN axton_descriptor d ON d.context=q.descriptor JOIN axton_mutation_queue_operation o ON o.mutation_id=q.id ORDER BY q.id,o.step"

func run(_ path: String) async throws {
  try Client.configureApplicationData(
    at: FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-driver-\(getpid())/application"))
  guard let url = URL(string: "http://127.0.0.1:1") else { throw Failed("bad URL") }
  let connection = ConnectionConfiguration(url: url, token: { "offline" })
  for _ in 0..<2 {
    do {
      let unexpected = try await GeneratedClient.open(
        at: URL(fileURLWithPath: path), stream: "User:viewer", connection: connection)
      await unexpected.client.close()
      throw Failed("legacy adoption unexpectedly succeeded")
    } catch let error as AxtonError {
      try check("\(error)".contains("unsupported Store format"), "legacy protocol refusal: \(error)")
    }
  }
  var first: String?
  for run in 0..<2 {
    let c = try await GeneratedClient.open(
      at: URL(fileURLWithPath: "\(path).bound"), stream: "User:viewer", connection: connection)
    do {
      try await c.client.connection?.pause()
      if run == 0 {
        _ = try await c.mutations.add(
          AddInput(todo: TodoCreate(id: "live", title: "persisted", channel: "opaque Channel")))
        _ = try await c.transaction { tx in
          try await tx.mutations.retitle(
            RetitleInput(todo: RetitleTodoUpdate(id: "live", title: "local edited")))
        }
        _ = try await c.mutations.edit(
          EditInput(todo: EditTodoUpdate(id: "live", channel: "pending Channel")))
      }
      let row = try await c.models.todo.get(TodoIdentity(id: "live"))
      try check(
        row?.title == "local edited" && row?.channel == "pending Channel", "local and pending data")
      // The two seed Mutations (Add, Retitle) and Edit.
      try check(try await c.client.syncState().pending == 3, "durable pending")
      let saved = try await c.client.readSQL(queuedIntents)
      try check(saved.count == 3, "three saved intents")
      let bytes = try canonical(saved)
      if run == 0 {
        first = bytes
      } else {
        try check(bytes == first, "exact queued intent after reopen")
      }
    } catch {
      await c.client.close()
      throw error
    }
    await c.client.close()
  }
  print(
    "generated Swift: legacy adoption refused twice; bound local Mutations and exact queued intent survive reopen"
  )
}

let arguments = CommandLine.arguments.dropFirst()
do {
  guard arguments.count == 1, let path = arguments.first else {
    FileHandle.standardError.write(Data("usage: axton-swift-reopen PATH\n".utf8))
    exit(2)
  }
  try await run(path)
} catch {
  FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
  exit(1)
}
