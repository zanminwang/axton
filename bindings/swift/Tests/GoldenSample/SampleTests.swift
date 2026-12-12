// The compiler's committed output for fixtures/swift/sample (generated.swift,
// linked from fixtures/swift/golden/sample.swift), run against the real
// runtime and Rust core: the facades generated code builds are the ones the
// runtime serves.
import Axton
import Foundation
import Testing

@Suite struct GeneratedSampleTests {
  static func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "axton-golden-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Process-wide, once: the same path the other test targets use.
  static let applicationData: Void = {
    try! Axton.Client.configureApplicationData(
      at: FileManager.default.temporaryDirectory
        .appendingPathComponent("axton-swift-tests-\(getpid())/application"))
  }()

  @Test func generatedFacadesWorkAgainstTheCore() async throws {
    _ = Self.applicationData
    let directory = try Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = try await GeneratedClient.open(at: directory.appendingPathComponent("s.db"), stream: "User:a")

    // A create with defaults, through `Mutations`, seen by a typed watch.
    var watch = client.models.item.watch(where: ItemFilter(day: "d")).makeAsyncIterator()
    #expect(try await watch.next() == [])
    let call = try await client.mutations.addItem(AddItemInput(item: ItemCreate(day: "d", kind: .text, text: "hi")))
    #expect(call.status == .pending)
    let rows = try #require(try await watch.next())
    #expect(rows.map(\.text) == ["hi"])
    let item = try #require(rows.first)
    #expect(try await client.models.item.get(item.identity) == item)
    #expect(try await client.models.item.query(where: ItemFilter(text: .null)) == [])

    // A transaction through the generated facade: read, then an update.
    let edit = try await client.transaction { tx in
      let current = try #require(try await tx.models.item.get(item.identity))
      #expect(current.text == "hi")
      return try await tx.mutations.editItem(EditItemInput(item: EditItemItemUpdate(id: item.id, text: .null)))
    }
    #expect(edit.status == .pending)
    #expect(try await watch.next()?.first?.text == nil)
    #expect(try await client.models.item.query(where: ItemFilter(text: .null)).map(\.id) == [item.id])
    #expect(try await client.models.item.attachments(item.identity) == [])

    // A Query needs a connection: offline it fails as a CallError whose
    // execution is unknown.
    do {
      _ = try await client.queries.findItems(day: "d")
      Issue.record("a Query ran offline")
    } catch let error as CallError {
      #expect(error.code == "action.unavailable" && error.execution == .unknown)
    }
    await client.client.close()
    #expect(try await watch.next() == nil)
  }
}
