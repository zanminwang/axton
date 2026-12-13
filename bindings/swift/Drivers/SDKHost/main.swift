// Port of integration/sdk/client.dart: the generated Swift client against a
// real AXTON host (HTTP/WebSocket, SQLite and PostgreSQL).
//
//   axton-swift-sdk-host URL
import Axton
import Foundation

struct Failed: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

func check(_ value: Bool, _ message: String) throws {
  if !value { throw Failed(message) }
}

func run(_ url: String) async throws {
  try Client.configureApplicationData(
    at: FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-driver-\(getpid())/application"))
  guard let url = URL(string: url) else { throw Failed("bad URL \(url)") }
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("axton-sdk-swift-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = try await GeneratedClient.open(
    at: directory.appendingPathComponent("db"), stream: "User:swift",
    connection: ConnectionConfiguration(url: url, token: { "swift" }))
  do {
    try await client.client.bootstrap()
    let accepted = try await client.mutations.publish(
      PublishInput(entry: EntryCreate(id: "swift-entry", text: " canonical swift "), call: "private"))
    let result = try await accepted.value
    try check(result.entry.text == "canonical swift", "typed canonical completion")
    try check(
      try await client.models.entry.get(EntryIdentity(id: "swift-entry"))?.text == "canonical swift",
      "canonical local write")
    let refused = try await client.mutations.publish(
      PublishInput(entry: EntryCreate(id: "swift-refused", text: "refuse"), call: "normal"))
    do {
      _ = try await refused.value
      throw Failed("typed refusal")
    } catch let error as CallError {
      try check(error.code == "publish.refused", "typed refusal")
    }
    try check(
      try await client.models.entry.get(EntryIdentity(id: "swift-refused")) == nil,
      "refused optimism rolled back")
    try check(
      try await client.queries.find(id: "swift-entry", store: false).entry?.text == "canonical swift",
      "Query snapshot")
    try check(
      try await client.models.entry.fetch(EntryIdentity(id: "swift-entry"), store: false)?.text
        == "canonical swift",
      "Fetch snapshot")
    try check(try await client.queries.find(id: "absent").entry == nil, "missing Query")
    do {
      _ = try await client.queries.find(id: "refused-query")
      throw Failed("refused Query returned success")
    } catch let error as CallError {
      try check(
        error.code == "find.denied" && error.execution == .rejected,
        "Query refusal keeps native completion ABI")
    }
    print("Swift actual host: PASS")
  } catch {
    await client.client.close()
    throw error
  }
  await client.client.close()
}

let arguments = CommandLine.arguments.dropFirst()
do {
  guard arguments.count == 1, let url = arguments.first else {
    FileHandle.standardError.write(Data("usage: axton-swift-sdk-host URL\n".utf8))
    exit(2)
  }
  try await run(url)
} catch {
  FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
  exit(1)
}
