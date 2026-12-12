//! The Swift client emitter. Its output follows section 5 of the
//! [Swift client interface](../../../docs/superpowers/specs/2026-12-12-swift-client-interface-design.md):
//! it calls only the runtime symbols listed in section 5.1 and provides the
//! declarations of section 5.2. Unlike the TypeScript and Dart emitters it
//! has its own type helpers, because Swift needs qualified names, optionals
//! and `FieldValue` where they use one boolean.
use crate::current_operations::CurrentOperations;
use crate::emit::{arr, deprecation, lower, s};
use axton_core::CallKind;
use serde_json::Value;
use std::collections::BTreeSet;
use std::fmt::Write;

/// Swift keywords that may still be used as an identifier between backticks.
const KEYWORDS: &[&str] = &[
    "Any",
    "as",
    "associatedtype",
    "break",
    "case",
    "catch",
    "class",
    "continue",
    "default",
    "defer",
    "deinit",
    "do",
    "else",
    "enum",
    "extension",
    "fallthrough",
    "false",
    "fileprivate",
    "for",
    "func",
    "guard",
    "if",
    "import",
    "in",
    "inout",
    "internal",
    "is",
    "let",
    "nil",
    "open",
    "operator",
    "precedencegroup",
    "private",
    "protocol",
    "public",
    "repeat",
    "rethrows",
    "return",
    "static",
    "struct",
    "subscript",
    "super",
    "switch",
    "throw",
    "throws",
    "true",
    "try",
    "typealias",
    "var",
    "where",
    "while",
    "async",
    "await",
    "some",
    "any",
];

/// Names that cannot be an identifier even between backticks, or that would
/// break the generated declarations that use them.
const UNUSABLE: &[&str] = &["_", "self", "Self", "init", "Type", "Protocol"];

/// Top-level names the Swift output declares or qualifies with.
const GENERATED_NAMES: &[&str] = &[
    "Swift",
    "Foundation",
    "Axton",
    "ModelIdentity",
    "ModelFilter",
    "ModelOrder",
    "TransactionModels",
    "ApplicationTransaction",
    "schema",
];

/// Members the runtime conformances require of a Model or a record type.
const RESERVED_FIELDS: &[&str] = &[
    "record",
    "createRecord",
    "jsonValue",
    "identity",
    "hashValue",
];

/// Members of `Axton.ModelReads` and `Axton.LiveModel` that a relation
/// accessor declared in an extension must not take.
const MODEL_MEMBERS: &[&str] = &[
    "get",
    "query",
    "related",
    "referencing",
    "port",
    "watch",
    "live",
    "syncState",
    "fetch",
    "client",
];

fn ident(name: &str) -> String {
    if KEYWORDS.contains(&name) {
        format!("`{name}`")
    } else {
        name.to_string()
    }
}

/// A Swift string literal whose value is `text`.
fn string(text: &str) -> String {
    let mut out = String::from("\"");
    for c in text.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => write!(out, "\\u{{{:x}}}", c as u32).unwrap(),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// A raw string literal with enough `#` that no escape or interpolation can
/// start inside it.
fn raw_string(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut need = 1;
    for (i, c) in chars.iter().enumerate() {
        if *c == '"' || *c == '\\' {
            let run = chars[i + 1..].iter().take_while(|c| **c == '#').count();
            need = need.max(run + 1);
        }
    }
    let hashes = "#".repeat(need);
    format!("{hashes}\"{text}\"{hashes}")
}

fn deprecated(reason: Option<&Value>, indent: &str) -> String {
    match reason {
        None => String::new(),
        Some(Value::String(r)) => format!(
            "{indent}@available(*, deprecated, message: {})\n",
            string(r)
        ),
        Some(_) => format!("{indent}@available(*, deprecated)\n"),
    }
}

/// The qualified Swift type of a schema type.
fn ty(t: &Value) -> String {
    match s(t, "kind") {
        "list" => format!("[{}]", ty(&t["element"])),
        "enum" => s(t, "name").to_string(),
        _ => match s(t, "name") {
            "boolean" => "Swift.Bool",
            "int" => "Swift.Int",
            "float" => "Swift.Double",
            "dateTime" => "Foundation.Date",
            "uuid" => "Foundation.UUID",
            _ => "Swift.String",
        }
        .to_string(),
    }
}

fn nullable(f: &Value) -> bool {
    f["nullable"] == true
}

fn defaulted(f: &Value) -> bool {
    f.get("createDefault").is_some_and(|d| !d.is_null())
}

/// The type of a field in a record: `T` or `T?`.
fn field_type(f: &Value) -> String {
    if nullable(f) {
        format!("{}?", ty(&f["type"]))
    } else {
        ty(&f["type"])
    }
}

/// The type of an optional-to-write field in a filter, an update or a
/// defaulted create: `T?`, or `FieldValue<T>` for a nullable field (3.9).
fn omittable_type(f: &Value) -> String {
    if nullable(f) {
        format!("Axton.FieldValue<{}>", ty(&f["type"]))
    } else {
        format!("{}?", ty(&f["type"]))
    }
}

fn omittable_default(f: &Value) -> &'static str {
    if nullable(f) { ".omitted" } else { "nil" }
}

/// One stored member of a generated struct. A deprecated member is stored
/// as `_name` behind a deprecated accessor, so the generated code itself,
/// which reads the storage, raises no deprecation warning.
struct Slot {
    name: String,
    ty: String,
    default: Option<String>,
    deprecation: Option<Value>,
}

impl Slot {
    fn new(name: &str, ty: String, default: Option<&str>, deprecation: Option<&Value>) -> Slot {
        Slot {
            name: name.to_string(),
            ty,
            default: default.map(str::to_string),
            deprecation: deprecation.cloned(),
        }
    }

    /// The expression the generated code reads and writes.
    fn storage(&self) -> String {
        if self.deprecation.is_some() {
            format!("_{}", self.name)
        } else {
            ident(&self.name)
        }
    }

    fn declare(&self, o: &mut String) {
        let name = ident(&self.name);
        match &self.deprecation {
            None => writeln!(o, "    public var {name}: {}", self.ty).unwrap(),
            Some(_) => {
                writeln!(o, "    private var _{}: {}", self.name, self.ty).unwrap();
                o.push_str(&deprecated(self.deprecation.as_ref(), "    "));
                writeln!(
                    o,
                    "    public var {name}: {ty} {{\n        get {{ _{raw} }}\n        set {{ _{raw} = newValue }}\n    }}",
                    ty = self.ty,
                    raw = self.name
                )
                .unwrap();
            }
        }
    }

    /// `if let` / assignment line that stores an omittable field into `record`.
    fn store_omittable(&self, nullable: bool, indent: &str) -> String {
        let k = &self.name;
        let storage = self.storage();
        if nullable {
            format!("{indent}record[\"{k}\"] = {storage}.wireValue\n")
        } else if self.deprecation.is_some() {
            format!("{indent}if let value = {storage} {{ record[\"{k}\"] = value.jsonValue }}\n")
        } else {
            format!("{indent}if let {storage} {{ record[\"{k}\"] = {storage}.jsonValue }}\n")
        }
    }

    fn entry(&self) -> String {
        format!("\"{}\": {}.jsonValue", self.name, self.storage())
    }
}

fn public_init(params: &[Slot]) -> String {
    let list = params
        .iter()
        .map(|p| match &p.default {
            Some(d) => format!("{}: {} = {d}", ident(&p.name), p.ty),
            None => format!("{}: {}", ident(&p.name), p.ty),
        })
        .collect::<Vec<_>>()
        .join(", ");
    let mut o = String::new();
    writeln!(o, "    public init({list}) {{").unwrap();
    for p in params {
        writeln!(o, "        self.{} = {}", p.storage(), ident(&p.name)).unwrap();
    }
    o.push_str("    }\n");
    o
}

fn record_literal(entries: &[String], indent: &str) -> String {
    if entries.is_empty() {
        return "[:]".into();
    }
    let mut o = String::from("[\n");
    for e in entries {
        writeln!(o, "{indent}    {e},").unwrap();
    }
    write!(o, "{indent}]").unwrap();
    o
}

/// The body of a `record` getter: required entries in a literal, the rest
/// stored afterwards.
fn record_body(required: &[String], optional: &[String], indent: &str) -> String {
    let mut o = String::new();
    let literal = record_literal(required, indent);
    if optional.is_empty() {
        writeln!(o, "{indent}{literal}").unwrap();
    } else {
        writeln!(o, "{indent}var record: Axton.Record = {literal}").unwrap();
        for line in optional {
            o.push_str(line);
        }
        writeln!(o, "{indent}return record").unwrap();
    }
    o
}

fn is_identity(m: &Value, f: &Value) -> bool {
    arr(m, "identity").contains(&f["name"])
}

fn upper(name: &str) -> String {
    let mut chars = name.chars();
    format!("{}{}", chars.next().unwrap().to_uppercase(), chars.as_str())
}

/// Refuse schemas whose names would break the Swift output. Only the Swift
/// target does this: the names are fine in TypeScript and Dart.
pub fn check(v: &Value) -> Result<(), String> {
    let mut errors = vec![];
    let schema = &v["schema"];
    let mut types = arr(schema, "models")
        .iter()
        .map(|m| ("Model", s(m, "name")))
        .collect::<Vec<_>>();
    types.extend(arr(schema, "enums").iter().map(|e| ("Enum", s(e, "name"))));
    for (kind, name) in types {
        if GENERATED_NAMES.contains(&name) {
            errors.push(format!(
                "{kind} name {name} is reserved for the Swift target: the generated code declares or qualifies with it"
            ));
        }
    }
    let bad_member = |what: &str, owner: &str, name: &str, errors: &mut Vec<String>| {
        if UNUSABLE.contains(&name) {
            errors.push(format!(
                "{what} {owner}.{name} cannot be a Swift identifier, even between backticks"
            ));
        } else if RESERVED_FIELDS.contains(&name) {
            errors.push(format!(
                "{what} {owner}.{name} collides with a member the generated Swift conformances require"
            ));
        }
    };
    let mut seen = BTreeSet::new();
    let models = arr(schema, "models")
        .iter()
        .chain(v["abstractModels"].as_array().into_iter().flatten());
    for m in models {
        for f in arr(m, "fields") {
            if seen.insert((s(m, "name"), s(f, "name"))) {
                bad_member("field", s(m, "name"), s(f, "name"), &mut errors);
            }
        }
    }
    for e in arr(schema, "enums") {
        for value in arr(e, "values") {
            let value = value.as_str().unwrap();
            if UNUSABLE.contains(&value)
                || ["rawValue", "hashValue", "allCases", "jsonValue"].contains(&value)
            {
                errors.push(format!(
                    "enum value {}.{value} collides with a Swift member of the generated enum",
                    s(e, "name")
                ));
            }
        }
    }
    for m in arr(schema, "models") {
        let accessors = arr(m, "relations").iter().map(|r| s(r, "name")).chain(
            arr(v, "inverses")
                .iter()
                .filter(|i| i["model"] == m["name"])
                .map(|i| s(i, "name")),
        );
        for name in accessors {
            if MODEL_MEMBERS.contains(&name) || UNUSABLE.contains(&name) {
                errors.push(format!(
                    "relation {}.{name} collides with a member of the Swift model facade",
                    s(m, "name")
                ));
            }
        }
    }
    for (name, _, action) in CurrentOperations::new(v).iter() {
        let method = lower(name);
        let (taken, owner) = if crate::action_names::kind(action) == CallKind::Mutation {
            ("port", "Mutations")
        } else {
            ("client", "Queries")
        };
        if method == taken {
            errors.push(format!(
                "operation name {name} is reserved for the Swift target: its method would collide with {owner}.{taken}"
            ));
        }
        for input in arr(action, "inputs") {
            let input = s(input, "name");
            if UNUSABLE.contains(&input) || input == "record" {
                errors.push(format!(
                    "input {name}.{input} cannot be used by the Swift target"
                ));
            }
        }
    }
    if errors.is_empty() {
        Ok(())
    } else {
        Err(errors.join("\n"))
    }
}

/// The Swift source of a client for the compiled schema `v`.
pub fn swift(v: &Value) -> Result<String, String> {
    check(v)?;
    let current = CurrentOperations::new(v);
    let models = arr(&v["schema"], "models");
    let has_actions = !arr(v, "actions").is_empty();
    let mut o = String::from(
        "// Generated by axton. Do not edit.\nimport Axton\nimport Foundation\n\nprivate typealias _AxtonContract = Axton.GeneratedContract.V1\n\n",
    );
    writeln!(
        o,
        "/// The compiled schema, as one raw string literal with enough `#` to need no escapes.\npublic let schema = Axton.Schema(json: {})\n",
        raw_string(&v["schema"].to_string())
    )
    .unwrap();
    for en in arr(&v["schema"], "enums") {
        enum_type(v, en, &mut o);
    }
    for m in models {
        model_type(v, m, &mut o);
        identity_type(v, m, &mut o);
        filter_type(v, m, &mut o);
        order_type(m, &mut o);
        if has_actions {
            update_type(v, &format!("{}Update", s(m, "name")), m, None, &mut o);
        }
        create_types(v, m, &mut o);
    }
    relations(v, &mut o);
    if has_actions {
        operations(v, &current, &mut o);
    }
    facades(v, &current, &mut o);
    Ok(o)
}

fn enum_type(v: &Value, en: &Value, o: &mut String) {
    let n = s(en, "name");
    let protocols =
        "Swift.String, Swift.Sendable, Swift.Hashable, Swift.CaseIterable, Axton.RecordValue";
    writeln!(o, "public enum {n}: {protocols} {{").unwrap();
    let mut any_deprecated = false;
    for value in arr(en, "values") {
        let value = value.as_str().unwrap();
        let reason = deprecation(v, "enumValue", &[("enum", n), ("value", value)]);
        any_deprecated |= reason.is_some();
        o.push_str(&deprecated(reason, "    "));
        writeln!(o, "    case {}", ident(value)).unwrap();
    }
    if any_deprecated {
        // `CaseIterable` cannot be synthesized beside an `@available` case, and
        // naming a deprecated case here would warn: build the list from raw values.
        let raws = arr(en, "values")
            .iter()
            .map(|x| string(x.as_str().unwrap()))
            .collect::<Vec<_>>()
            .join(", ");
        writeln!(
            o,
            "\n    public static var allCases: [{n}] {{ [{raws}].compactMap {{ {n}(rawValue: $0) }} }}"
        )
        .unwrap();
    }
    o.push_str("}\n\n");
}

fn model_slot(v: &Value, model: &str, f: &Value, ty: String, default: Option<&str>) -> Slot {
    Slot::new(
        s(f, "name"),
        ty,
        default,
        deprecation(v, "field", &[("model", model), ("field", s(f, "name"))]),
    )
}

fn model_type(v: &Value, m: &Value, o: &mut String) {
    let n = s(m, "name");
    let fields = arr(m, "fields");
    writeln!(o, "public struct {n}: Axton.Model, Swift.Identifiable {{").unwrap();
    writeln!(o, "    public static let modelName = {}", string(n)).unwrap();
    writeln!(o, "    public static let modelVersion = {}", m["version"]).unwrap();
    writeln!(o, "    public typealias ModelFilter = {n}Filter").unwrap();
    writeln!(o, "    public typealias ModelOrder = {n}Order\n").unwrap();
    let slots = fields
        .iter()
        .map(|f| model_slot(v, n, f, field_type(f), None))
        .collect::<Vec<_>>();
    for slot in &slots {
        slot.declare(o);
    }
    o.push('\n');
    o.push_str(&public_init(&slots));
    o.push_str("\n    public init(record: Axton.Record) throws {\n");
    for slot in &slots {
        writeln!(
            o,
            "        {} = try record.value(\"{}\")",
            slot.storage(),
            slot.name
        )
        .unwrap();
    }
    o.push_str("    }\n\n    public var record: Axton.Record {\n");
    let entries = slots.iter().map(Slot::entry).collect::<Vec<_>>();
    o.push_str(&record_body(&entries, &[], "        "));
    o.push_str("    }\n\n");
    writeln!(
        o,
        "    public var identity: {n}Identity {{ {n}Identity({}) }}",
        arr(m, "identity")
            .iter()
            .map(|x| {
                let storage = slots
                    .iter()
                    .find(|s| x == s.name.as_str())
                    .unwrap()
                    .storage();
                format!("{}: {storage}", ident(x.as_str().unwrap()))
            })
            .collect::<Vec<_>>()
            .join(", ")
    )
    .unwrap();
    if !fields.iter().any(|f| f["name"] == "id") {
        writeln!(o, "    public var id: {n}Identity {{ identity }}").unwrap();
    }
    o.push_str("}\n\n");
}

fn identity_type(v: &Value, m: &Value, o: &mut String) {
    let n = s(m, "name");
    let fields = arr(m, "fields")
        .iter()
        .filter(|f| is_identity(m, f))
        .collect::<Vec<_>>();
    writeln!(
        o,
        "public struct {n}Identity: Axton.RecordCodable, Swift.Hashable {{"
    )
    .unwrap();
    let slots = fields
        .iter()
        .map(|f| model_slot(v, n, f, field_type(f), None))
        .collect::<Vec<_>>();
    for slot in &slots {
        slot.declare(o);
    }
    o.push('\n');
    o.push_str(&public_init(&slots));
    o.push_str("    public init(record: Axton.Record) throws {\n");
    for slot in &slots {
        writeln!(
            o,
            "        {} = try record.value(\"{}\")",
            slot.storage(),
            slot.name
        )
        .unwrap();
    }
    o.push_str("    }\n    public var record: Axton.Record {\n");
    let entries = slots.iter().map(Slot::entry).collect::<Vec<_>>();
    o.push_str(&record_body(&entries, &[], "        "));
    o.push_str("    }\n}\n\n");
}

fn filter_type(v: &Value, m: &Value, o: &mut String) {
    let n = s(m, "name");
    let fields = arr(m, "fields")
        .iter()
        .filter(|f| f["type"]["kind"] != "list")
        .collect::<Vec<_>>();
    writeln!(o, "public struct {n}Filter: Axton.RecordFilter {{").unwrap();
    let slots = fields
        .iter()
        .map(|f| model_slot(v, n, f, omittable_type(f), Some(omittable_default(f))))
        .collect::<Vec<_>>();
    for slot in &slots {
        slot.declare(o);
    }
    o.push('\n');
    o.push_str(&public_init(&slots));
    o.push_str("\n    public var record: Axton.Record {\n");
    let stores = slots
        .iter()
        .zip(&fields)
        .map(|(slot, f)| slot.store_omittable(nullable(f), "        "))
        .collect::<Vec<_>>();
    o.push_str(&record_body(&[], &stores, "        "));
    o.push_str("    }\n}\n\n");
}

fn order_type(m: &Value, o: &mut String) {
    let n = s(m, "name");
    let scalars = arr(m, "fields")
        .iter()
        .filter(|f| f["type"]["kind"] == "scalar")
        .map(|f| ident(s(f, "name")))
        .collect::<Vec<_>>();
    writeln!(o, "public struct {n}Order: Axton.RecordOrder {{").unwrap();
    if scalars.is_empty() {
        o.push_str("    public enum Field: Swift.String, Swift.Sendable {}\n");
    } else {
        writeln!(
            o,
            "    public enum Field: Swift.String, Swift.Sendable {{ case {} }}",
            scalars.join(", ")
        )
        .unwrap();
    }
    o.push_str("    public var field: Field\n    public var descending: Swift.Bool\n    public init(_ field: Field, descending: Swift.Bool = false) {\n        self.field = field\n        self.descending = descending\n    }\n    public var record: Axton.Record {\n        [\"field\": .string(field.rawValue), \"direction\": .string(descending ? \"descending\" : \"ascending\")]\n    }\n}\n\n");
}

/// An update operand: the identity, then each allowed patch field. Encode only.
fn update_type(v: &Value, name: &str, m: &Value, allowed: Option<&Vec<Value>>, o: &mut String) {
    let model = s(m, "name");
    writeln!(o, "/// The update operand of a Mutation: identity, then only the fields to change.\npublic struct {name}: Swift.Sendable {{").unwrap();
    let mut slots = vec![];
    let mut stores = vec![];
    let mut required = vec![];
    for f in arr(m, "fields") {
        if is_identity(m, f) {
            let slot = model_slot(v, model, f, field_type(f), None);
            required.push(slot.entry());
            slots.push(slot);
        } else if allowed.is_none_or(|a| a.contains(&f["name"])) {
            let slot = model_slot(v, model, f, omittable_type(f), Some(omittable_default(f)));
            stores.push(slot.store_omittable(nullable(f), "        "));
            slots.push(slot);
        }
    }
    for slot in &slots {
        slot.declare(o);
    }
    o.push('\n');
    o.push_str(&public_init(&slots));
    o.push_str("\n    var record: Axton.Record {\n");
    o.push_str(&record_body(&required, &stores, "        "));
    o.push_str("    }\n}\n\n");
}

/// `{Model}CreateInput` and `{Model}Create`: a defaulted field may be left out.
fn create_types(v: &Value, m: &Value, o: &mut String) {
    let n = s(m, "name");
    let fields = arr(m, "fields");
    writeln!(o, "/// What a create of {n} accepts: a complete `{n}`, or a `{n}Create` that omits fields with schema defaults.\npublic protocol {n}CreateInput: Swift.Sendable {{\n    var createRecord: Axton.Record {{ get }}\n}}\n").unwrap();
    writeln!(
        o,
        "extension {n}: {n}CreateInput {{\n    public var createRecord: Axton.Record {{ record }}\n}}\n"
    )
    .unwrap();
    writeln!(o, "public struct {n}Create: {n}CreateInput {{").unwrap();
    let mut slots = vec![];
    let mut required = vec![];
    let mut stores = vec![];
    for f in fields {
        if defaulted(f) {
            let slot = model_slot(v, n, f, omittable_type(f), Some(omittable_default(f)));
            stores.push(slot.store_omittable(nullable(f), "        "));
            slots.push(slot);
        } else {
            let slot = model_slot(v, n, f, field_type(f), None);
            required.push(slot.entry());
            slots.push(slot);
        }
    }
    for slot in &slots {
        slot.declare(o);
    }
    o.push('\n');
    let omitted = fields
        .iter()
        .filter(|f| defaulted(f))
        .map(|f| format!("`{}`", s(f, "name")))
        .collect::<Vec<_>>();
    if !omitted.is_empty() {
        writeln!(
            o,
            "    /// {} may be left out: each has a schema default.",
            omitted.join(", ")
        )
        .unwrap();
    }
    o.push_str(&public_init(&slots));
    o.push_str("\n    public var createRecord: Axton.Record {\n");
    o.push_str(&record_body(&required, &stores, "        "));
    o.push_str("    }\n}\n\n");
}

fn relations(v: &Value, o: &mut String) {
    let mut first = true;
    for m in arr(&v["schema"], "models") {
        let n = s(m, "name");
        let forward = arr(m, "relations");
        let inverse = arr(v, "inverses")
            .iter()
            .filter(|i| i["model"] == m["name"])
            .collect::<Vec<_>>();
        if forward.is_empty() && inverse.is_empty() {
            continue;
        }
        if first {
            o.push_str("// Relation accessors: declared once, available on `client.models` and `tx.models`.\n\n");
            first = false;
        }
        writeln!(o, "extension Axton.ModelReads where M == {n} {{").unwrap();
        for r in forward {
            let (name, target) = (s(r, "name"), s(r, "target"));
            writeln!(o, "    /// `{n}.{name}`: the forward relation.\n    public func {}(_ identity: {n}Identity) async throws -> {target}? {{\n        try await related(\"{name}\", of: identity)\n    }}", ident(name)).unwrap();
        }
        for i in inverse {
            let (name, target, reference) = (s(i, "name"), s(i, "target"), s(i, "reference"));
            if i["list"] == true {
                writeln!(o, "    /// `{n}.{name}`: the inverse collection.\n    public func {}(_ identity: {n}Identity) async throws -> [{target}] {{\n        try await referencing(identity, relation: \"{reference}\")\n    }}", ident(name)).unwrap();
            } else {
                // The compiler requires a unique foreign key for a singular inverse.
                writeln!(o, "    /// `{n}.{name}`: the inverse relation; the schema guarantees at most one record.\n    public func {}(_ identity: {n}Identity) async throws -> {target}? {{\n        let rows: [{target}] = try await referencing(identity, relation: \"{reference}\")\n        return rows.first\n    }}", ident(name)).unwrap();
            }
        }
        o.push_str("}\n\n");
    }
}

/// The Swift type of an operation input.
fn input_type_of(arg: &Value, action: &str) -> String {
    if arg["kind"] == "value" {
        let base = ty(&arg["type"]);
        return if arg["list"] == true {
            format!("[{base}]")
        } else if arg["nullable"] == true {
            format!("{base}?")
        } else {
            base
        };
    }
    let model = s(arg, "model");
    let base = match s(arg, "operation") {
        "create" => format!("any {model}CreateInput"),
        "delete" => format!("{model}Identity"),
        "update" if arg["allowedPatchFields"].is_array() => {
            format!("{action}{}Update", upper(s(arg, "name")))
        }
        "update" => format!("{model}Update"),
        _ => unreachable!(),
    };
    match s(arg, "cardinality") {
        "optional" => format!("({base})?"),
        "list" => format!("[{base}]"),
        _ => base,
    }
}

fn output_type(field: &Value) -> String {
    let base = match s(field, "kind") {
        "value" => ty(&field["type"]),
        "deleteIdentity" => format!("{}Identity", s(field, "model")),
        "model" => s(field, "model").to_string(),
        _ => unreachable!(),
    };
    match s(field, "cardinality") {
        "optional" => format!("{base}?"),
        "list" => format!("[{base}]"),
        _ if field["kind"] == "value" && nullable(field) => format!("{base}?"),
        _ => base,
    }
}

/// How an input reaches the wire: a required `record` entry, or a statement
/// for an optional operand that is left out when `nil`.
enum Encoded {
    Entry(String),
    Store(String),
}

fn encode_input(arg: &Value, storage: &str, indent: &str) -> Encoded {
    let k = s(arg, "name");
    if arg["kind"] == "value" {
        return Encoded::Entry(format!("\"{k}\": {storage}.jsonValue"));
    }
    let one = |x: &str| match s(arg, "operation") {
        "create" => format!("Axton.JSONValue.object({x}.createRecord)"),
        _ => format!("Axton.JSONValue.object({x}.record)"),
    };
    match s(arg, "cardinality") {
        "list" => Encoded::Entry(format!(
            "\"{k}\": Axton.JSONValue.array({storage}.map {{ {} }})",
            one("$0")
        )),
        "optional" => Encoded::Store(format!(
            "{indent}if let value = {storage} {{ record[\"{k}\"] = {} }}\n",
            one("value")
        )),
        _ => Encoded::Entry(format!("\"{k}\": {}", one(storage))),
    }
}

fn operations(v: &Value, current: &CurrentOperations<'_>, o: &mut String) {
    let models = arr(&v["schema"], "models");
    for (name, _, action) in current.iter() {
        // Restricted update operands get a type of their own per slot.
        for arg in arr(action, "inputs") {
            if arg["kind"] == "model"
                && arg["operation"] == "update"
                && arg["allowedPatchFields"].is_array()
            {
                let model = action["input"]["models"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .chain(models.iter())
                    .find(|m| m["name"] == arg["model"])
                    .unwrap();
                update_type(
                    v,
                    &format!("{name}{}Update", upper(s(arg, "name"))),
                    model,
                    arg["allowedPatchFields"].as_array(),
                    o,
                );
            }
        }
        if crate::action_names::kind(action) == CallKind::Mutation {
            input_type(v, name, action, o);
        }
        output_struct(name, action, o);
    }
}

fn input_type(v: &Value, name: &str, action: &Value, o: &mut String) {
    let inputs = arr(action, "inputs");
    writeln!(o, "public struct {name}Input: Swift.Sendable {{").unwrap();
    let mut slots = vec![];
    let mut required = vec![];
    let mut stores = vec![];
    for arg in inputs {
        let k = s(arg, "name");
        let optional = arg["kind"] == "model" && arg["cardinality"] == "optional";
        let slot = Slot::new(
            k,
            input_type_of(arg, name),
            optional.then_some("nil"),
            deprecation(v, "slot", &[("mutation", name), ("slot", k)]),
        );
        match encode_input(arg, &slot.storage(), "        ") {
            Encoded::Entry(e) => required.push(e),
            Encoded::Store(line) => stores.push(line),
        }
        slots.push(slot);
    }
    for slot in &slots {
        slot.declare(o);
    }
    if !slots.is_empty() {
        o.push('\n');
    }
    o.push_str(&public_init(&slots));
    o.push_str("    var record: Axton.Record {\n");
    o.push_str(&record_body(&required, &stores, "        "));
    o.push_str("    }\n}\n\n");
}

fn output_struct(name: &str, action: &Value, o: &mut String) {
    let outputs = arr(action, "outputs");
    if outputs.is_empty() {
        return;
    }
    writeln!(o, "public struct {name}Output: Swift.Sendable {{").unwrap();
    for f in outputs {
        writeln!(
            o,
            "    public var {}: {}",
            ident(s(f, "name")),
            output_type(f)
        )
        .unwrap();
    }
    o.push_str("\n    init(record: Axton.Record) throws {\n");
    for f in outputs {
        let k = s(f, "name");
        writeln!(o, "        self.{} = try record.value(\"{k}\")", ident(k)).unwrap();
    }
    o.push_str("    }\n}\n\n");
}

/// The result type and the decode closure of an operation.
fn result(name: &str, action: &Value) -> (String, String) {
    if arr(action, "outputs").is_empty() {
        ("Swift.Void".into(), "{ _ in }".into())
    } else {
        (
            format!("{name}Output"),
            format!("{{ try {name}Output(record: Axton.Record(jsonValue: $0)) }}"),
        )
    }
}

/// The store parameter of a Query: `store` unless a business input uses the name.
fn store_param(action: &Value) -> String {
    let taken = |n: &str| arr(action, "inputs").iter().any(|i| i["name"] == n);
    let mut name = if taken("store") {
        "outputStore"
    } else {
        "store"
    }
    .to_string();
    while taken(&name) {
        name.push('_');
    }
    name
}

fn models_struct(
    models: &[Value],
    name: &str,
    wrapper: &str,
    init_param: &str,
    init: &str,
    o: &mut String,
) {
    writeln!(o, "public struct {name}: Swift.Sendable {{").unwrap();
    for m in models {
        let n = s(m, "name");
        writeln!(o, "    public let {}: {wrapper}<{n}>", ident(&lower(n))).unwrap();
    }
    if models.is_empty() {
        writeln!(o, "    init({init_param}) {{}}").unwrap();
    } else {
        writeln!(o, "    init({init_param}) {{").unwrap();
        for m in models {
            writeln!(o, "        {} = {init}", ident(&lower(s(m, "name")))).unwrap();
        }
        o.push_str("    }\n");
    }
    o.push_str("}\n\n");
}

fn facades(v: &Value, current: &CurrentOperations<'_>, o: &mut String) {
    let models = arr(&v["schema"], "models");
    models_struct(
        models,
        "LiveModels",
        "Axton.LiveModel",
        "_ client: Axton.Client",
        "Axton.LiveModel(client)",
        o,
    );
    models_struct(
        models,
        "TransactionModels",
        "Axton.ModelReader",
        "_ port: any Axton.ModelReading",
        "Axton.ModelReader(port)",
        o,
    );
    o.push_str(
        "public struct Mutations: Swift.Sendable {\n    let port: any Axton.MutationSubmitting\n",
    );
    for (name, version, action) in current.of_kind(CallKind::Mutation) {
        let (out, decode) = result(name, action);
        writeln!(o, "\n    public func {}(_ input: {name}Input) async throws -> Axton.Call<{out}> {{\n        try await port.submitMutation(\"{name}\", version: {version}, arguments: input.record) {decode}\n    }}", ident(&lower(name))).unwrap();
    }
    o.push_str("}\n\npublic struct Queries: Swift.Sendable {\n    let client: Axton.Client\n");
    for (name, version, action) in current.of_kind(CallKind::Query) {
        let (out, decode) = result(name, action);
        let store = store_param(action);
        let mut params = vec![];
        let mut required = vec![];
        let mut stores = vec![];
        for arg in arr(action, "inputs") {
            let k = s(arg, "name");
            let optional = arg["kind"] == "model" && arg["cardinality"] == "optional";
            params.push(format!(
                "{}: {}{}",
                ident(k),
                input_type_of(arg, name),
                if optional { " = nil" } else { "" }
            ));
            match encode_input(arg, &ident(k), "        ") {
                Encoded::Entry(e) => required.push(e),
                Encoded::Store(line) => stores.push(line),
            }
        }
        params.push(format!("{}: Swift.Bool = true", ident(&store)));
        writeln!(
            o,
            "\n    public func {}({}) async throws -> {out} {{",
            ident(&lower(name)),
            params.join(", ")
        )
        .unwrap();
        let arguments = if stores.is_empty() {
            record_literal(&required, "        ")
        } else {
            writeln!(
                o,
                "        var arguments: Axton.Record = {}",
                record_literal(&required, "        ")
            )
            .unwrap();
            for line in &stores {
                o.push_str(&line.replace("record[", "arguments["));
            }
            "arguments".to_string()
        };
        writeln!(o, "        return try await self.client.invokeQuery(\"{name}\", version: {version}, arguments: {arguments}, store: {}) {decode}\n    }}", ident(&store)).unwrap();
    }
    o.push_str("}\n\n");
    o.push_str("public struct ApplicationTransaction: Swift.Sendable {\n    public let transaction: Axton.Transaction\n    public var models: TransactionModels { TransactionModels(transaction) }\n    public var mutations: Mutations { Mutations(port: transaction) }\n    public var rejections: Axton.TransactionRejections { transaction.rejections }\n    public var failures: Axton.TransactionFailures { transaction.failures }\n}\n\n");
    o.push_str("public struct GeneratedClient: Swift.Sendable {\n    public let client: Axton.Client\n\n    public static func open(\n        at file: Foundation.URL,\n        stream: Swift.String,\n        connection: Axton.ConnectionConfiguration? = nil,\n        prerequisites: [Swift.String: Axton.PrerequisiteHandler] = [:],\n        onReport: (@Sendable (Axton.ClientReport) -> Swift.Void)? = nil\n    ) async throws -> GeneratedClient {\n        GeneratedClient(client: try await Axton.Client.open(\n            at: file, schema: schema, stream: stream, connection: connection, prerequisites: prerequisites,\n            onReport: onReport))\n    }\n\n    public var models: LiveModels { LiveModels(client) }\n    public var mutations: Mutations { Mutations(port: client) }\n    public var queries: Queries { Queries(client: client) }\n\n    public func transaction<T: Swift.Sendable>(\n        _ body: @escaping @Sendable (ApplicationTransaction) async throws -> T\n    ) async throws -> T {\n        try await client.transaction { try await body(ApplicationTransaction(transaction: $0)) }\n    }\n}\n");
}
