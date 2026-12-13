//! Store file state. Store and queue tables are the durable lifecycle truth.
use crate::{
    Client, ClientStore, Result, Schema, ddl,
    engine::{Engine, as_u64},
    invalid,
};
use axton_core::canonical_json;
use axton_protocols::wire;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

pub(crate) const DDL: &str = r#"
CREATE TABLE axton_store(singleton INTEGER PRIMARY KEY CHECK(singleton=1), format INTEGER NOT NULL CHECK(format=5), id TEXT NOT NULL, stream TEXT NOT NULL, materialization TEXT NOT NULL, schema_descriptor TEXT NOT NULL, next_mutation_id INTEGER NOT NULL DEFAULT 1, next_local_sequence INTEGER NOT NULL DEFAULT 1, last_acknowledged_batch_id INTEGER NOT NULL DEFAULT 0, start_cursor INTEGER, bootstrap_cursor INTEGER, cursor INTEGER, generation INTEGER NOT NULL DEFAULT 1);
CREATE TABLE axton_descriptor(context TEXT PRIMARY KEY, materialization TEXT NOT NULL, descriptor TEXT NOT NULL, projection_generation TEXT NOT NULL);
CREATE TABLE axton_mutation_queue(id INTEGER PRIMARY KEY, name TEXT NOT NULL, descriptor_version INTEGER NOT NULL, descriptor TEXT NOT NULL REFERENCES axton_descriptor(context), batch_id INTEGER, batch_digest TEXT, sync_cursor INTEGER, outcome_materialization TEXT, result TEXT, targets TEXT, rejection_code TEXT, rejection_message TEXT, rejection_acknowledged INTEGER NOT NULL DEFAULT 0, reconciled INTEGER NOT NULL DEFAULT 0, diverged INTEGER NOT NULL DEFAULT 0);
CREATE TABLE axton_mutation_queue_operation(mutation_id INTEGER NOT NULL REFERENCES axton_mutation_queue(id) ON DELETE CASCADE, step INTEGER NOT NULL, local_sequence INTEGER NOT NULL UNIQUE, input_path TEXT, kind TEXT NOT NULL, model TEXT, identity TEXT, operation TEXT NOT NULL, value TEXT, owner_history TEXT NOT NULL, PRIMARY KEY(mutation_id,step));
CREATE TABLE axton_mutation_dependency(ordinal INTEGER NOT NULL REFERENCES axton_mutation_queue(id) ON DELETE CASCADE, depends_on INTEGER NOT NULL REFERENCES axton_mutation_queue(id), kind TEXT NOT NULL, PRIMARY KEY(ordinal,depends_on), CHECK(depends_on<ordinal));
CREATE TABLE axton_mutation_prerequisite(ordinal INTEGER NOT NULL REFERENCES axton_mutation_queue(id) ON DELETE CASCADE,key TEXT NOT NULL,error TEXT,PRIMARY KEY(ordinal,key));
CREATE TABLE axton_local_write(sequence INTEGER PRIMARY KEY, ordinal INTEGER NOT NULL,position INTEGER,disposition TEXT NOT NULL,model TEXT NOT NULL,identity TEXT NOT NULL,op TEXT NOT NULL,"values" TEXT);
CREATE INDEX axton_local_write_record ON axton_local_write(model,identity,sequence);
CREATE INDEX axton_queue_operation_record ON axton_mutation_queue_operation(model,identity,mutation_id,step);
CREATE TABLE axton_authority(model TEXT NOT NULL,identity TEXT NOT NULL,evidence TEXT NOT NULL,base TEXT NOT NULL DEFAULT 'null',PRIMARY KEY(model,identity));
CREATE TRIGGER axton_queue_frozen_update BEFORE UPDATE OF name,descriptor_version,descriptor,batch_id ON axton_mutation_queue WHEN OLD.batch_id IS NOT NULL AND (NEW.name<>OLD.name OR NEW.descriptor_version<>OLD.descriptor_version OR NEW.descriptor<>OLD.descriptor OR NEW.batch_id IS NOT OLD.batch_id) BEGIN SELECT RAISE(ABORT,'assigned mutation is immutable'); END;
CREATE TRIGGER axton_operation_frozen_update BEFORE UPDATE ON axton_mutation_queue_operation WHEN OLD.input_path IS NOT NULL AND EXISTS(SELECT 1 FROM axton_mutation_queue WHERE id=OLD.mutation_id AND batch_id IS NOT NULL) BEGIN SELECT RAISE(ABORT,'assigned input is immutable'); END;
CREATE TRIGGER axton_operation_frozen_insert BEFORE INSERT ON axton_mutation_queue_operation WHEN NEW.input_path IS NOT NULL AND EXISTS(SELECT 1 FROM axton_mutation_queue WHERE id=NEW.mutation_id AND batch_id IS NOT NULL) BEGIN SELECT RAISE(ABORT,'assigned input is immutable'); END;
CREATE TRIGGER axton_queue_frozen_delete BEFORE DELETE ON axton_mutation_queue WHEN OLD.batch_id>(SELECT last_acknowledged_batch_id FROM axton_store) BEGIN SELECT RAISE(ABORT,'possibly sent Mutation cannot be cancelled'); END;
CREATE TRIGGER axton_operation_frozen_delete BEFORE DELETE ON axton_mutation_queue_operation WHEN OLD.input_path IS NOT NULL AND EXISTS(SELECT 1 FROM axton_mutation_queue WHERE id=OLD.mutation_id AND batch_id IS NOT NULL AND reconciled=0) BEGIN SELECT RAISE(ABORT,'assigned input is immutable'); END;
CREATE TRIGGER axton_queue_assignment BEFORE UPDATE OF batch_id ON axton_mutation_queue WHEN OLD.batch_id IS NULL AND NEW.batch_id IS NOT NULL AND (NEW.batch_id<>(SELECT last_acknowledged_batch_id+1 FROM axton_store) OR EXISTS(SELECT 1 FROM axton_mutation_queue WHERE batch_id>(SELECT last_acknowledged_batch_id FROM axton_store) AND (batch_id<>NEW.batch_id OR batch_digest IS NOT NULL))) BEGIN SELECT RAISE(ABORT,'Batch membership is fixed'); END;
"#;
/// A frozen Batch's digest never changes. Created with `DDL` and again when
/// open removes `batch_materialization` from an earlier file.
const QUEUE_ENVELOPE: &str = "CREATE TRIGGER axton_queue_envelope BEFORE UPDATE OF batch_digest ON axton_mutation_queue WHEN OLD.batch_digest IS NOT NULL AND NEW.batch_digest IS NOT OLD.batch_digest BEGIN SELECT RAISE(ABORT,'Batch envelope is immutable'); END;";
/// Files written before the Batch stopped carrying the schema version keep it
/// in `batch_materialization`. That was also the contract each saved outcome's
/// snapshots were loaded in, so it becomes the outcome's label.
const DROP_BATCH_MATERIALIZATION: &str = "DROP TRIGGER axton_queue_envelope; ALTER TABLE axton_mutation_queue ADD COLUMN outcome_materialization TEXT; UPDATE axton_mutation_queue SET outcome_materialization=batch_materialization WHERE sync_cursor IS NOT NULL; ALTER TABLE axton_mutation_queue DROP COLUMN batch_materialization;";
/// Files written by 0.6.0 also keep a desired materialization and an enabled
/// descriptor in `axton_store`. Open compares the schema with
/// `materialization` alone, so they carry nothing.
const DROP_DESIRED_MATERIALIZATION: &str = "ALTER TABLE axton_store DROP COLUMN desired_materialization; ALTER TABLE axton_store DROP COLUMN enabled_descriptor;";
/// Files written while direct Model writes existed have
/// `axton_local_replica_layer`, which nothing reads; open drops it.
const DROP_LOCAL_REPLICA_LAYER: &str = "DROP TABLE IF EXISTS axton_local_replica_layer;";
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoreStatus {
    pub context: wire::RequestContext,
    pub next_mutation_id: u64,
    pub next_local_sequence: u64,
    pub last_acknowledged_batch_id: u64,
    pub start_cursor: Option<u64>,
    pub bootstrap_cursor: Option<u64>,
    pub cursor: Option<u64>,
}
/// Refuse a Stream that spells a UUID in uppercase. Streams are compared
/// exactly, by the server and by an application's `authorizeStream`, and
/// UUIDs are lowercase everywhere else (the core canonicalises `uuid` fields,
/// JavaScript, Dart and Postgres write them so): `User:<UUID>` built from
/// Swift's `uuidString` would be refused by the server as another user's.
/// A UUID is five runs of hex digits, 8-4-4-4-12, joined by single hyphens,
/// that no other letter or digit touches: in a longer token (more digits, or
/// a letter against it) it is not a UUID. Hyphens around it are separators.
pub fn check_stream_case(stream: &str) -> Result<()> {
    let bytes = stream.as_bytes();
    // Every maximal run of hex digits, as (start, end).
    let mut runs = vec![];
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_hexdigit() {
            let start = i;
            while i < bytes.len() && bytes[i].is_ascii_hexdigit() {
                i += 1;
            }
            runs.push((start, i));
        } else {
            i += 1;
        }
    }
    for window in runs.windows(5) {
        let lengths: Vec<usize> = window.iter().map(|(start, end)| end - start).collect();
        let joined = window
            .windows(2)
            .all(|pair| pair[1].0 == pair[0].1 + 1 && bytes[pair[0].1] == b'-');
        let (first, last) = (window[0].0, window[4].1);
        let touched = (first > 0 && bytes[first - 1].is_ascii_alphanumeric())
            || (last < bytes.len() && bytes[last].is_ascii_alphanumeric());
        let uuid = &stream[first..last];
        if lengths == [8, 4, 4, 4, 12]
            && joined
            && !touched
            && uuid.bytes().any(|b| b.is_ascii_uppercase())
        {
            return Err(invalid(format!(
                "Stream \"{stream}\" spells a UUID in uppercase ({uuid}); Streams are compared \
                 exactly and UUIDs are lowercase: lowercase it"
            )));
        }
    }
    Ok(())
}
pub fn admit<S: ClientStore>(store: &mut S, stream: &str) -> Result<bool> {
    axton_core::check_stream(stream)?;
    check_stream_case(stream)?;
    let names = store
        .query(
            "SELECT name FROM sqlite_schema WHERE type='table' AND name LIKE 'axton_%'",
            &[],
        )?
        .rows;
    if names.is_empty() {
        return Ok(false);
    }
    if !names.iter().any(|r| r[0] == "axton_store") {
        return Err(invalid("unsupported Store format"));
    }
    let rows = store
        .query("SELECT format,stream FROM axton_store", &[])?
        .rows;
    if rows.len() != 1 || rows[0][0] != 5 {
        return Err(invalid("unsupported Store format"));
    }
    if rows[0][1] != stream {
        return Err(invalid("Stream mismatch"));
    }
    let row=store.query("SELECT id,stream,materialization,schema_descriptor,next_mutation_id,next_local_sequence,last_acknowledged_batch_id,start_cursor,bootstrap_cursor,cursor,generation FROM axton_store",&[])?.rows;
    let r = &row[0];
    let context = wire::RequestContext {
        protocol: wire::PROTOCOL,
        store_id: r[0]
            .as_str()
            .ok_or_else(|| invalid("Store ID missing"))?
            .into(),
        stream: r[1].as_str().unwrap().into(),
        materialization: r[2]
            .as_str()
            .ok_or_else(|| invalid("materialization missing"))?
            .into(),
    };
    axton_protocols::wire::Validate::validate(&context)?;
    for value in &r[4..] {
        if !value.is_null() {
            axton_core::counter(as_u64(value)?)?;
        }
    }
    let descriptor = store
        .query(
            "SELECT descriptor FROM axton_descriptor WHERE context=?",
            &[r[3].clone()],
        )?
        .rows;
    if descriptor.len() != 1 {
        return Err(invalid("retained Store descriptor missing"));
    }
    for sql in [
        "SELECT id,name,descriptor_version,descriptor,batch_id,sync_cursor,result,targets,rejection_code,rejection_message,rejection_acknowledged,reconciled FROM axton_mutation_queue LIMIT 0",
        "SELECT mutation_id,step,local_sequence,input_path,model,identity,operation,value,owner_history FROM axton_mutation_queue_operation LIMIT 0",
        "SELECT sequence,ordinal,position,disposition,model,identity,op,\"values\" FROM axton_local_write LIMIT 0",
        "SELECT model,identity,evidence,base FROM axton_authority LIMIT 0",
    ] {
        store.query(sql, &[])?;
    }
    Ok(true)
}
/// The stored descriptor of `schema` under a projection generation:
/// its read materialization, retained-descriptor context and canonical text.
struct Descriptor {
    materialization: String,
    context: String,
    text: String,
}
impl Descriptor {
    fn new(schema: &Schema, projection_generation: &str) -> Result<Self> {
        let text = canonical_json(&serde_json::to_value(schema)?)?;
        let mut hash = Sha256::new();
        hash.update(b"axton:stored-descriptor:5\0");
        hash.update(text.as_bytes());
        hash.update([0]);
        hash.update(projection_generation.as_bytes());
        Ok(Self {
            materialization: wire::materialization_id(schema, projection_generation)?,
            context: format!("{:x}", hash.finalize()),
            text,
        })
    }
}
const INSERT_DESCRIPTOR: &str = "INSERT OR IGNORE INTO axton_descriptor(context,materialization,descriptor,projection_generation) VALUES(?,?,?,?)";
const SET_DESCRIPTOR: &str = "UPDATE axton_store SET schema_descriptor=?";
const SCHEMA_GENERATION: &str = "SELECT projection_generation FROM axton_descriptor WHERE context=(SELECT schema_descriptor FROM axton_store)";
impl<S: ClientStore> Client<S> {
    /// Open the Store. The projection generation is the one the backend last
    /// reported (stored with the schema descriptor), so a reopen never undoes
    /// a server-driven change; a fresh file starts at "1".
    pub fn open(mut store: S, schema: Schema, stream: &str) -> Result<Self> {
        schema.validate()?;
        let existing = admit(&mut store, stream)?;
        let projection = if existing {
            store
                .query(SCHEMA_GENERATION, &[])?
                .rows
                .first()
                .and_then(|r| r[0].as_str().map(str::to_owned))
                .ok_or_else(|| invalid("Store descriptor missing"))?
        } else {
            "1".into()
        };
        let descriptor = Descriptor::new(&schema, &projection)?;
        let stored = if existing {
            let old=store.query("SELECT descriptor FROM axton_descriptor WHERE context=(SELECT schema_descriptor FROM axton_store)",&[])?.rows;
            let old: Schema = serde_json::from_str(
                old.first()
                    .and_then(|r| r.first())
                    .ok_or_else(|| invalid("Store descriptor missing"))?
                    .as_str()
                    .ok_or_else(|| invalid("descriptor missing"))?,
            )?;
            for m in &old.models {
                if let Some(new) = schema.models.iter().find(|n| n.name == m.name)
                    && new.version < m.version
                {
                    return Err(invalid("Model version regressed"));
                }
            }
            Some(old)
        } else {
            None
        };
        store.begin()?;
        let opened = (|| {
            if !existing {
                store.execute_batch(DDL)?;
                store.execute_batch(QUEUE_ENVELOPE)?;
                store.execute("INSERT INTO axton_store(singleton,format,id,stream,materialization,schema_descriptor) VALUES(1,5,?,?,?,?)",&[json!(uuid::Uuid::new_v4().to_string()),json!(stream),json!(descriptor.materialization),json!(descriptor.context)])?;
            }
            if !store
                .query(
                    "SELECT 1 FROM pragma_table_info('axton_store') WHERE name='desired_materialization'",
                    &[],
                )?
                .rows
                .is_empty()
            {
                store.execute_batch(DROP_DESIRED_MATERIALIZATION)?;
            }
            if !store
                .query(
                    "SELECT 1 FROM pragma_table_info('axton_mutation_queue') WHERE name='batch_materialization'",
                    &[],
                )?
                .rows
                .is_empty()
            {
                store.execute_batch(DROP_BATCH_MATERIALIZATION)?;
                store.execute_batch(QUEUE_ENVELOPE)?;
            }
            store.execute_batch(DROP_LOCAL_REPLICA_LAYER)?;
            let reset = ddl::reconcile(&mut store, stored.as_ref(), &schema)?;
            for model in &reset {
                for table in RECORD_STATE {
                    store.execute(
                        &format!("DELETE FROM {table} WHERE model=?"),
                        &[json!(model)],
                    )?;
                }
            }
            store.execute(
                INSERT_DESCRIPTOR,
                &[
                    json!(descriptor.context),
                    json!(descriptor.materialization),
                    json!(descriptor.text),
                    json!(projection),
                ],
            )?;
            store.execute(SET_DESCRIPTOR, &[json!(descriptor.context)])?;
            let unchanged = store
                .query(
                    "SELECT 1 FROM axton_store WHERE materialization<>?",
                    &[json!(descriptor.materialization)],
                )?
                .rows
                .is_empty();
            let mut changes = BTreeSet::new();
            let mut engine = Engine::new(&mut store, &schema, &mut changes, false);
            engine.purge_retired_writes()?;
            if !unchanged || !reset.is_empty() {
                engine.upgrade(&descriptor.materialization)?;
            } else {
                // Network plans do not survive a reopen.
                engine.clear_delivery_staging()?;
            }
            let rows = store
                .query("SELECT id,generation FROM axton_store", &[])?
                .rows;
            Ok::<_, axton_core::Error>((
                rows[0][0].as_str().unwrap().to_owned(),
                as_u64(&rows[0][1])?,
            ))
        })();
        let (client_id, generation) = match opened {
            Ok(v) => v,
            Err(e) => {
                store.rollback()?;
                return Err(e);
            }
        };
        if let Err(e) = store.commit() {
            let _ = store.rollback();
            return Err(e);
        }
        Ok(Self {
            store,
            schema,
            client_id,
            generation,
            watchers: vec![],
            watcher_ids: 0,
            session: None,
            last_changed: BTreeSet::new(),
            model_changes: Default::default(),
            last_bootstrap: BTreeSet::new(),
            shared: Default::default(),
        })
    }
    pub fn request_context(&mut self) -> Result<wire::RequestContext> {
        self.view(|e| e.context())
    }
    pub fn store_status(&mut self) -> Result<StoreStatus> {
        let context = self.request_context()?;
        self.view(|e|{let r=e.rows("SELECT next_mutation_id,next_local_sequence,last_acknowledged_batch_id,start_cursor,bootstrap_cursor,cursor FROM axton_store",&[])?.rows.remove(0);Ok(StoreStatus{context,next_mutation_id:as_u64(&r[0])?,next_local_sequence:as_u64(&r[1])?,last_acknowledged_batch_id:as_u64(&r[2])?,start_cursor:r[3].as_u64(),bootstrap_cursor:r[4].as_u64(),cursor:r[5].as_u64()})})
    }
}
impl<S: ClientStore> Engine<'_, S> {
    pub fn context(&mut self) -> Result<wire::RequestContext> {
        let r = self
            .rows("SELECT id,stream,materialization FROM axton_store", &[])?
            .rows
            .remove(0);
        Ok(wire::RequestContext {
            protocol: wire::PROTOCOL,
            store_id: r[0].as_str().unwrap().into(),
            stream: r[1].as_str().unwrap().into(),
            materialization: r[2].as_str().unwrap().into(),
        })
    }
    pub(crate) fn allocate(&mut self, column: &str) -> Result<u64> {
        let n = as_u64(
            &self
                .scalar(&format!("SELECT {column} FROM axton_store"), &[])?
                .ok_or_else(|| invalid("Store missing"))?,
        )?;
        let next = n
            .checked_add(1)
            .filter(|v| *v <= axton_core::MAX_SAFE_INTEGER)
            .ok_or_else(|| invalid("counter exhausted"))?;
        self.exec(
            "axton_store",
            &format!("UPDATE axton_store SET {column}=?"),
            &[json!(next)],
        )?;
        Ok(n)
    }
}
/// Engine tables that hold state for one record, keyed by Model and identity.
const RECORD_STATE: [&str; 2] = ["axton_local_write", "axton_authority"];
impl<S: ClientStore> Engine<'_, S> {
    /// Delete every record: all Model rows, before-images and engine state.
    pub(crate) fn delete_records(&mut self) -> Result<()> {
        for model in self.schema.models.clone() {
            for table in [model.name.clone(), ddl::before_table(&model.name)] {
                self.exec(&table, &format!("DELETE FROM {}", ddl::quote(&table)), &[])?;
            }
        }
        for table in RECORD_STATE {
            self.exec(table, &format!("DELETE FROM {table}"), &[])?;
        }
        Ok(())
    }
    /// Adopt the projection generation a handshake reported. A change writes
    /// the descriptor for the app schema under it and upgrades the Store to
    /// its materialization in the handshake's transaction.
    pub(crate) fn adopt_generation(&mut self, projection_generation: &str) -> Result<()> {
        if self
            .scalar(SCHEMA_GENERATION, &[])?
            .as_ref()
            .and_then(|v| v.as_str())
            == Some(projection_generation)
        {
            return Ok(());
        }
        let d = Descriptor::new(self.schema, projection_generation)?;
        self.exec(
            "axton_descriptor",
            INSERT_DESCRIPTOR,
            &[
                json!(d.context),
                json!(d.materialization),
                json!(d.text),
                json!(projection_generation),
            ],
        )?;
        self.exec("axton_store", SET_DESCRIPTOR, &[json!(d.context)])?;
        self.upgrade(&d.materialization)
    }
    /// The upgrade: adopt `materialization` and ask for Bootstrap again from
    /// the Sync position (`B` absent, `S = C`), dropping network plans. Rows,
    /// evidence and the queue stay; a Store without `C` keeps no positions.
    fn upgrade(&mut self, materialization: &str) -> Result<()> {
        self.exec(
            "axton_store",
            "UPDATE axton_store SET materialization=?,bootstrap_cursor=NULL,start_cursor=cursor",
            &[json!(materialization)],
        )?;
        self.clear_delivery_staging()
    }
}

#[cfg(test)]
mod stream_case {
    use super::check_stream_case;
    #[test]
    fn only_a_uuid_spelled_in_uppercase_is_refused() {
        for refused in [
            "User:0F8FAD5B-D9CB-469F-A165-70867728950E",
            "User:0f8fad5b-d9cb-469f-a165-70867728950E",
            "0F8FAD5B-D9CB-469F-A165-70867728950E",
            "Team:x/0F8FAD5B-D9CB-469F-A165-70867728950E/inbox",
            "user-0F8FAD5B-D9CB-469F-A165-70867728950E",
            "AB-0F8FAD5B-D9CB-469F-A165-70867728950E-AB",
        ] {
            assert!(check_stream_case(refused).is_err(), "{refused}");
        }
        for accepted in [
            "Team-A",
            "User:ABCDEF",
            "User:0f8fad5b-d9cb-469f-a165-70867728950e",
            // Longer hex tokens that contain a UUID-shaped run.
            "Key:0F8FAD5B-D9CB-469F-A165-70867728950EAB",
            "Key:AB0F8FAD5B-D9CB-469F-A165-70867728950E",
            "Key:X0F8FAD5B-D9CB-469F-A165-70867728950E",
            "Key:0F8FAD5B-D9CB-469F-A165-70867728950EX",
            "0123456789ABCDEF0123456789ABCDEF",
        ] {
            assert!(check_stream_case(accepted).is_ok(), "{accepted}");
        }
    }
}
