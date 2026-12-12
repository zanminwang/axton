// Runs the generated code of fixtures/swift/sample against the runtime stub:
// the wire form of every kind of operand, and the calls the facades make.
import Axton
import Foundation

final class Recorder: ModelReading, MutationSubmitting, @unchecked Sendable {
    var calls: [String] = []
    var arguments: Record = [:]
    func read(_ model: String, identity: Record) async throws -> Record? { nil }
    func query(_ model: String, _ query: Record) async throws -> [Record] { [] }
    func related(_ model: String, identity: Record, relation: String) async throws -> Record? {
        calls.append("related \(model) \(relation) \(identity)")
        return nil
    }
    func referencing(_ model: String, identity: Record, source: String, relation: String) async throws -> [Record] {
        calls.append("referencing \(model) \(source) \(relation) \(identity)")
        return []
    }
    func submitMutation<Output: Sendable>(
        _ name: String, version: Int, arguments: Record, decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Call<Output> {
        calls.append("mutation \(name) \(version)")
        self.arguments = arguments
        return Call(id: "1")
    }
}

func check(_ condition: Bool, _ message: String) {
    if !condition {
        print("FAIL: \(message)")
        exit(1)
    }
}

let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
let lower = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
let when = Date(timeIntervalSince1970: 1_700_000_000.123456)

// Omitted, null and value stay apart in filters, updates and creates (3.9).
check(ItemFilter().record.isEmpty, "an empty filter has no keys")
check(ItemFilter(text: .null).record == ["text": .null], "a null filter is explicit")
check(ItemFilter(text: .value("a"), createdAt: when).record["text"] == .string("a"), "a text filter")
check(ItemFilter(day: "d").record == ["day": .string("d")], "a day filter")
check(ItemUpdate(id: id).record == ["id": .string(lower)], "an update leaves fields out")
check(ItemUpdate(id: id, text: .null).record["text"] == .null, "an update can write null")
check(ItemUpdate(id: id, day: "x").record["day"] == .string("x"), "an update patches a plain field")
check(EditItemItemUpdate(id: id, text: .value("t")).record == ["id": .string(lower), "text": .string("t")], "a slot update")

// A create may leave out fields with defaults, and writes a nil nullable as null.
let create = ItemCreate(day: "2026-12-12", kind: .photo, text: nil)
check(create.createRecord == ["day": .string("2026-12-12"), "kind": .string("photo"), "text": .null], "create omits defaults")
check(ItemCreate(id: id, day: "d", kind: .text, text: "t", createdAt: when).createRecord["createdAt"] == .string("2023-11-14T22:13:20.123Z"), "dates carry three fractional digits")

// A model round-trips through its record.
let item = Item(id: id, day: "d", kind: .voice, text: nil, createdAt: when.axtonPrecision)
let decoded = try Item(record: item.record)
check(decoded.record == item.record, "a model decodes what it encodes")
check(item.identity == ItemIdentity(id: id) && item.id == id, "identity and Identifiable")
check(ItemKind.allCases == [.photo, .text, .voice], "enum cases")
check(item.createRecord == item.record, "a complete model is a create input")
do {
    var bad = item.record
    bad["kind"] = .string("sound")
    _ = try Item(record: bad)
    check(false, "an unknown enum raw value must not decode")
} catch {}

// Order terms.
check(ItemOrder(.createdAt, descending: true).record == ["field": .string("createdAt"), "direction": .string("descending")], "order")

// Mutations: the name, the version, the encoded input.
let recorder = Recorder()
let mutations = Mutations(port: recorder)
_ = try await mutations.addItem(AddItemInput(item: create))
check(recorder.calls == ["mutation AddItem 1"], "addItem submits AddItem v1")
check(recorder.arguments == ["item": .object(create.createRecord)], "addItem encodes its create operand")
_ = try await mutations.editItem(EditItemInput(item: EditItemItemUpdate(id: id, text: .null)))
check(recorder.arguments == ["item": .object(["id": .string(lower), "text": .null])], "editItem encodes its update operand")

// Relations go through the two ModelReads calls, on a transaction's reader and a client's alike.
let reader = ModelReader<Attachment>(recorder)
check(try await reader.item(AttachmentIdentity(id: id)) == nil, "a missing related record is nil")
check(try await ModelReader<Item>(recorder).attachments(ItemIdentity(id: id)).isEmpty, "an inverse list")
check(
    recorder.calls.suffix(2) == [
        "related Attachment item [\"id\": Axton.JSONValue.string(\"\(lower)\")]",
        "referencing Item Attachment item [\"id\": Axton.JSONValue.string(\"\(lower)\")]",
    ], "relation calls: \(recorder.calls)")

// The output of an operation decodes from its record.
let output = try AddItemOutput(record: ["item": item.jsonValue])
check(output.item.record == item.record, "an output decodes its model")
print("swift driver: ok")
