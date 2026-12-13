// The TypeScript client in clients.test.mjs: the same JSON-lines protocol as
// the Swift driver (bindings/swift/Drivers/RoundTrip/main.swift, `serve`),
// over the same round-trip fixture. One request per stdin line, `{id, op,
// ...}`; the answer is `{id, ok: true, value}` or `{id, ok: false, error:
// {kind, code, message}}`. Requests run concurrently. Watches send `{event:
// "rows", rows}` lines.
import { readFileSync } from "node:fs";
import { createInterface } from "node:readline";
import {
  CallError,
  GeneratedClient,
  type Call,
} from "../fixtures/round-trip/generated/client.ts";

type Row = { id: string; text: string; note: string | null };
const row = ({ id, text, note }: Row) => ({ id, text, note });
const sorted = (rows: Row[]) =>
  rows.map(row).sort((a, b) => a.id.localeCompare(b.id));
const send = (object: unknown) =>
  process.stdout.write(`${JSON.stringify(object)}\n`);

let client: GeneratedClient | undefined;
const calls = new Map<string, Call<any>>();
const stops: (() => void)[] = [];
const credential = { file: undefined as string | undefined, token: "", refreshes: 0 };
const readCredential = () =>
  readFileSync(credential.file!, "utf8").trim();

const opened = () => {
  if (!client) throw Error("not open");
  return client;
};

const ops: Record<string, (request: any) => Promise<unknown>> = {
  async open(request) {
    credential.file = request.credentialFile;
    credential.token = request.token ?? "demo-user";
    credential.refreshes = 0;
    if (credential.file) credential.token = readCredential();
    client = await GeneratedClient.open({
      path: request.path,
      stream: request.stream ?? "User:demo-user",
      connection: request.url
        ? {
            url: request.url,
            token: () => credential.token,
            options: credential.file
              ? {
                  refreshAuth: async () => {
                    credential.token = readCredential();
                    credential.refreshes += 1;
                  },
                }
              : {},
          }
        : undefined,
    });
    return {};
  },
  async bootstrap() {
    await opened().bootstrap();
    return {};
  },
  async get({ key }) {
    const found = await opened().models.entry.get({ id: key });
    return found ? row(found) : null;
  },
  async query() {
    return sorted(await opened().models.entry.query());
  },
  /** The server's `FindEntry` Query, not stored: a direct call. */
  async find({ key }) {
    const found = await opened().queries.findEntry({ id: key }, { store: false });
    return found.entry ? row(found.entry) : null;
  },
  async edit({ key, text, handle }) {
    calls.set(
      handle,
      await opened().mutations.editEntry({ entry: { id: key, text } }),
    );
    return {};
  },
  async wait({ handle }) {
    const call = calls.get(handle);
    if (!call) throw Error("no such call");
    const outcome = await call.wait();
    if (outcome.error) throw outcome.error;
    return { text: outcome.result.entry.text };
  },
  async transaction({ edits = [], abort = false }) {
    const made = await opened().transaction(async (tx) => {
      const made: [string, Call<any>][] = [];
      for (const edit of edits)
        made.push([
          edit.handle,
          await tx.mutations.editEntry({
            entry: { id: edit.key, text: edit.text },
          }),
        ]);
      if (abort) throw Error("aborted by the scenario");
      return made;
    });
    for (const [handle, call] of made) calls.set(handle, call);
    return {};
  },
  async pending() {
    return (await opened().syncState()).pending;
  },
  async pause() {
    await opened().connection?.pause();
    return {};
  },
  async resume() {
    await opened().connection?.resume();
    return {};
  },
  async watch() {
    stops.push(
      opened().models.entry.watch({}, (rows) =>
        send({ event: "rows", rows: sorted(rows) }),
      ),
    );
    return {};
  },
  async refreshes() {
    return credential.refreshes;
  },
  async close() {
    for (const stop of stops.splice(0)) stop();
    await client?.close();
    client = undefined;
    return {};
  },
};

const describe = (error: any) =>
  error instanceof CallError
    ? { kind: "CallError", code: error.code }
    : {
        kind: "other",
        message: String(error?.message ?? error),
        ...(typeof error?.code === "string" ? { code: error.code } : {}),
      };

const running: Promise<void>[] = [];
send({ event: "ready" });
for await (const line of createInterface({ input: process.stdin })) {
  const request = JSON.parse(line);
  running.push(
    (async () => {
      try {
        const op = ops[request.op];
        if (!op) throw Error(`unknown op ${request.op}`);
        send({ id: request.id, ok: true, value: await op(request) });
      } catch (error) {
        send({ id: request.id, ok: false, error: describe(error) });
      }
    })(),
  );
}
await Promise.allSettled(running);
await ops.close!({});
