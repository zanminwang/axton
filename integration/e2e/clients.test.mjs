// The same scenarios, step for step, for every client language against a real
// AXTON server: the round-trip fixture backend (generated TypeScript backend,
// Prisma, PostgreSQL) in a child process that can be killed and restarted,
// reached through the proxy that can cut every connection. Each client runs
// as a process of its own (clients/ts-driver.mts; the Swift driver
// `axton-swift-round-trip serve`) and the scenario records what it observed.
// Every client must produce the identical transcript.
import test, { describe } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createServer } from "node:net";
import { createProxy } from "./proxy.mts";
import { clients, driver, server, until } from "./clients/harness.mjs";

const all = clients();

async function freePort() {
  const probe = createServer();
  await new Promise((resolve) => probe.listen(0, "127.0.0.1", resolve));
  const { port } = probe.address();
  await new Promise((resolve) => probe.close(resolve));
  return port;
}

/** A fresh database, server, proxy and directory for one scenario run. */
async function setup(client) {
  const dir = await mkdtemp(join(tmpdir(), `axton-clients-${client.name}-`));
  const credentialFile = join(dir, "credential");
  const backend = await server({ port: await freePort(), credentialFile });
  await backend.start(true);
  const proxy = await createProxy(backend.url);
  const drivers = [];
  let files = 0;
  const context = {
    dir,
    backend,
    proxy,
    credentialFile,
    /** A client process of `kind`, opened connected through the proxy. */
    async open(kind = client, options = {}) {
      const d = await driver(kind, `${kind.name}#${++files}`);
      drivers.push(d);
      await d.op("open", {
        path: options.path ?? join(dir, `${kind.name}-${files}.sqlite`),
        url: proxy.url,
        credentialFile,
        ...options,
      });
      return d;
    },
    /** Another device: the other language when there is one. */
    other() {
      return all.find((candidate) => candidate.name !== client.name) ?? client;
    },
    async text(key = "entry-1") {
      return (await backend.call("entry", { key }))?.text;
    },
    async close() {
      for (const d of drivers) await d.close().catch(() => {});
      await proxy.close();
      await backend.stop();
      await rm(dir, { recursive: true, force: true });
    },
  };
  return context;
}

/** Run `scenario` for every client; each must record `expected`. */
function scenario(name, expected, body, options = {}) {
  describe(name, () => {
    for (const client of all) {
      if (options.only && !options.only.includes(client.name)) continue;
      test(client.name, { timeout: 120000, ...options.test }, async () => {
        const context = await setup(client);
        const seen = [];
        const record = (step, value) => seen.push([step, value]);
        try {
          await body(context, record);
        } finally {
          await context.close();
        }
        assert.deepEqual(seen, expected);
      });
    }
  });
}

const entry = (text) => [{ id: "entry-1", text, note: null }];

scenario(
  "open, bootstrap, read; optimistic write confirmed by the server; refusal rolls back",
  [
    ["bootstrapped", { id: "entry-1", text: "Hello from the server", note: null }],
    ["optimistic", " optimistic "],
    ["pending", 1],
    ["server while paused", "Hello from the server"],
    ["confirmed", { text: "optimistic" }],
    ["settled", "optimistic"],
    ["pending after", 0],
    ["server", "optimistic"],
    ["refused", { kind: "CallError", code: "entry.denied" }],
    ["after refusal", "optimistic"],
  ],
  async (c, record) => {
    const x = await c.open();
    await x.op("bootstrap");
    record("bootstrapped", await x.op("get", { key: "entry-1" }));
    await x.op("pause");
    await x.op("edit", { key: "entry-1", text: " optimistic ", handle: "a" });
    record("optimistic", (await x.op("get", { key: "entry-1" })).text);
    record("pending", await x.op("pending"));
    record("server while paused", await c.text());
    await x.op("resume");
    record("confirmed", await x.op("wait", { handle: "a" }));
    record("settled", (await x.op("get", { key: "entry-1" })).text);
    record("pending after", await x.op("pending"));
    record("server", await c.text());
    await x.op("edit", { key: "entry-1", text: "reject", handle: "b" });
    record("refused", (await x.outcome("wait", { handle: "b" })).error);
    record("after refusal", (await x.op("get", { key: "entry-1" })).text);
  },
);

scenario(
  "another device's change arrives over the live socket",
  [
    ["watching", entry("Hello from the server")],
    ["other confirmed", { text: "from other" }],
    ["received", entry("from other")],
  ],
  async (c, record) => {
    const x = await c.open();
    await x.op("bootstrap");
    await x.op("watch");
    await until(() => x.rows?.length === 1, "the first rows");
    record("watching", x.rows);
    const other = await c.open(c.other());
    await other.op("bootstrap");
    await other.op("edit", { key: "entry-1", text: " from other ", handle: "o" });
    record("other confirmed", await other.op("wait", { handle: "o" }));
    // Nothing is asked of x: the change is pushed to it.
    await until(() => x.rows?.[0]?.text === "from other", "the pushed change");
    record("received", x.rows);
  },
);

scenario(
  "transactions: a committed body sends every write, a thrown body sends none",
  [
    ["first", { text: "tx one" }],
    ["second", { text: "tx two" }],
    ["server", "tx two"],
    ["aborted", { kind: "other", message: "aborted by the scenario" }],
    ["after abort", "tx two"],
    ["pending", 0],
    ["handler calls for the aborted body", 0],
  ],
  async (c, record) => {
    const x = await c.open();
    await x.op("bootstrap");
    await x.op("transaction", {
      edits: [
        { key: "entry-1", text: " tx one ", handle: "a" },
        { key: "entry-1", text: " tx two ", handle: "b" },
      ],
    });
    record("first", await x.op("wait", { handle: "a" }));
    record("second", await x.op("wait", { handle: "b" }));
    record("server", await c.text());
    const calls = await c.backend.call("handlerCalls");
    const aborted = await x.outcome("transaction", {
      edits: [{ key: "entry-1", text: " never ", handle: "c" }],
      abort: true,
    });
    record("aborted", aborted.error);
    record("after abort", (await x.op("get", { key: "entry-1" })).text);
    record("pending", await x.op("pending"));
    // Give a wrongly sent Mutation time to reach the server.
    await new Promise((resolve) => setTimeout(resolve, 500));
    record(
      "handler calls for the aborted body",
      (await c.backend.call("handlerCalls")) - calls,
    );
  },
);

scenario(
  "unsent work survives the client process being killed",
  [
    ["pending before the kill", 1],
    ["server before", "Hello from the server"],
    ["pending after restart", 1],
    ["read after restart", " unsent "],
    ["server", "unsent"],
    ["settled", "unsent"],
  ],
  async (c, record) => {
    const path = join(c.dir, "restart.sqlite");
    const x = await c.open(undefined, { path });
    await x.op("bootstrap");
    await x.op("pause");
    await x.op("edit", { key: "entry-1", text: " unsent ", handle: "a" });
    record("pending before the kill", await x.op("pending"));
    await x.kill();
    record("server before", await c.text());
    // A new process on the same file, paused until it has been read.
    const y = await c.open(undefined, { path, url: undefined });
    record("pending after restart", await y.op("pending"));
    record("read after restart", (await y.op("get", { key: "entry-1" })).text);
    await y.close();
    const z = await c.open(undefined, { path });
    await until(async () => (await c.text()) === "unsent", "the replayed edit");
    record("server", await c.text());
    await until(async () => (await z.op("pending")) === 0, "settled");
    record("settled", (await z.op("get", { key: "entry-1" })).text);
  },
);

scenario(
  "offline and back: the server is killed, edits wait, and sync resumes on restart",
  [
    ["optimistic while down", " while down "],
    ["pending while down", 1],
    ["confirmed after restart", { text: "while down" }],
    ["server", "while down"],
    ["received after restart", entry("after restart")],
  ],
  async (c, record) => {
    const x = await c.open();
    await x.op("bootstrap");
    await x.op("watch");
    await until(() => x.rows?.length === 1, "the first rows");
    await c.backend.kill();
    await x.op("edit", { key: "entry-1", text: " while down ", handle: "a" });
    record("optimistic while down", (await x.op("get", { key: "entry-1" })).text);
    await new Promise((resolve) => setTimeout(resolve, 1000));
    record("pending while down", await x.op("pending"));
    await c.backend.start(false);
    record("confirmed after restart", await x.op("wait", { handle: "a" }));
    record("server", await c.text());
    const other = await c.open(c.other());
    await other.op("bootstrap");
    await other.op("edit", { key: "entry-1", text: " after restart ", handle: "o" });
    await other.op("wait", { handle: "o" });
    await until(() => x.rows?.[0]?.text === "after restart", "the pushed change", 30000);
    record("received after restart", x.rows);
  },
);

scenario(
  "the socket is dropped: edits wait, and the client reconnects",
  [
    ["pending while cut", 1],
    ["server while cut", "Hello from the server"],
    ["confirmed after reconnect", { text: "dropped" }],
    ["received after reconnect", entry("after drop")],
  ],
  async (c, record) => {
    const x = await c.open();
    await x.op("bootstrap");
    await x.op("watch");
    await until(() => x.rows?.length === 1, "the first rows");
    c.proxy.down();
    await x.op("edit", { key: "entry-1", text: " dropped ", handle: "a" });
    await new Promise((resolve) => setTimeout(resolve, 1000));
    record("pending while cut", await x.op("pending"));
    record("server while cut", await c.text());
    c.proxy.up();
    record("confirmed after reconnect", await x.op("wait", { handle: "a" }));
    const other = await c.open(c.other());
    await other.op("bootstrap");
    await other.op("edit", { key: "entry-1", text: " after drop ", handle: "o" });
    await other.op("wait", { handle: "o" });
    await until(() => x.rows?.[0]?.text === "after drop", "the pushed change", 30000);
    record("received after reconnect", x.rows);
  },
);

scenario(
  "an expired credential is refused with 401 and refreshed through the app",
  [
    ["refreshes before", 0],
    ["confirmed with the new credential", { text: "fresh credential" }],
    ["server", "fresh credential"],
    ["refused credentials", ["demo-user.1"]],
    ["refreshes", 1],
  ],
  async (c, record) => {
    const x = await c.open();
    await x.op("bootstrap");
    record("refreshes before", await x.op("refreshes"));
    await c.backend.rotate();
    await x.op("edit", { key: "entry-1", text: " fresh credential ", handle: "a" });
    record("confirmed with the new credential", await x.op("wait", { handle: "a" }));
    record("server", await c.text());
    // One 401 for the one request that carried the old credential, and one
    // refresh through the application.
    record("refused credentials", await c.backend.call("refused"));
    record("refreshes", await x.op("refreshes"));
  },
);

scenario(
  "a conflict on every server retry: the edit waits with back-off, survives a restart, and settles in order",
  [
    ["pending while every attempt conflicts", 1],
    ["server while every attempt conflicts", "Hello from the server"],
    ["answered as contention, 2 to 4 times in 4 s", true],
    ["pending after a restart", 1],
    ["server once the conflict clears", "contended"],
    ["pending after", 0],
    ["pending behind the conflict", 2],
    ["refused after contention", { kind: "CallError", code: "entry.denied" }],
    ["the later edit, after it", { text: "after" }],
    ["server", "after"],
  ],
  async (c, record) => {
    const path = join(c.dir, "contended.sqlite");
    const x = await c.open(undefined, { path });
    await x.op("bootstrap");
    await c.backend.call("conflict", { on: true });
    const before = await c.backend.call("contentions");
    await x.op("edit", { key: "entry-1", text: " contended ", handle: "a" });
    await new Promise((resolve) => setTimeout(resolve, 4000));
    record("pending while every attempt conflicts", await x.op("pending"));
    record("server while every attempt conflicts", await c.text());
    const contended = (await c.backend.call("contentions")) - before;
    record("answered as contention, 2 to 4 times in 4 s", contended >= 2 && contended <= 4);
    // The app is killed while the edit waits for its next attempt.
    await x.kill();
    const y = await c.open(undefined, { path });
    record("pending after a restart", await y.op("pending"));
    await c.backend.call("conflict", { on: false });
    await until(async () => (await c.text()) === "contended", "the contended edit", 40000);
    record("server once the conflict clears", await c.text());
    await until(async () => (await y.op("pending")) === 0, "settled");
    record("pending after", await y.op("pending"));
    // A refused edit and a later one, both queued behind a conflict.
    await y.op("pause");
    await y.op("edit", { key: "entry-1", text: "reject", handle: "r" });
    await y.op("edit", { key: "entry-1", text: " after ", handle: "s" });
    await c.backend.call("conflict", { on: true });
    await y.op("resume");
    await new Promise((resolve) => setTimeout(resolve, 1500));
    record("pending behind the conflict", await y.op("pending"));
    await c.backend.call("conflict", { on: false });
    record("refused after contention", (await y.outcome("wait", { handle: "r" })).error);
    record("the later edit, after it", await y.op("wait", { handle: "s" }));
    record("server", await c.text());
  },
);

// `watchStatus()` exists only in Swift (the one addition to the Dart surface).
scenario(
  "watchStatus follows the real connection",
  [
    ["first", { connection: "offline", bootstrap: "waiting-for-initialization", initialized: false }],
    ["live with the bootstrap complete", true],
    ["live again after a server restart", true],
  ],
  async (c, record) => {
    const path = join(c.dir, "status.sqlite");
    const x = await c.open(undefined, { path, url: undefined });
    await x.op("watchStatus");
    await until(() => x.statuses.length >= 1, "the first status");
    const { event, ...first } = x.statuses[0];
    record("first", first);
    await x.op("close");
    const y = await c.open(undefined, { path });
    await y.op("watchStatus");
    await y.op("bootstrap");
    // The two can arrive in either order; wait for the status holding both.
    await until(
      () => y.statuses.some((s) => s.connection === "live" && s.bootstrap === "complete"),
      "live with the bootstrap complete",
    );
    record("live with the bootstrap complete", true);
    await c.backend.kill();
    await new Promise((resolve) => setTimeout(resolve, 1000));
    await c.backend.start(false);
    // A new socket: another device's change is pushed again.
    const other = await c.open(c.other());
    await other.op("bootstrap");
    await other.op("edit", { key: "entry-1", text: " after restart ", handle: "o" });
    await other.op("wait", { handle: "o" });
    await y.op("watch");
    await until(() => y.rows?.[0]?.text === "after restart", "the pushed change", 30000);
    // The change can arrive by the pull that follows the new handshake,
    // before the new socket's acknowledgement publishes `live`: wait for it.
    record(
      "live again after a server restart",
      await until(() => y.statuses.at(-1)?.connection === "live", "live again", 10000).then(
        () => true,
        () => false,
      ),
    );
  },
  { only: ["swift"] },
);

// Known core defect, run and reported but not failing the suite: a failed
// socket never clears `live` (crates/client/src/sync/downlink.rs), so the
// status still says live with the server gone.
scenario(
  "watchStatus leaves live when the server dies",
  [["left live within 5 s of the server dying", true]],
  async (c, record) => {
    const y = await c.open();
    await y.op("watchStatus");
    await y.op("bootstrap");
    await until(() => y.statuses.at(-1)?.connection === "live", "live");
    const before = y.statuses.length;
    await c.backend.kill();
    await until(
      () => y.statuses.slice(before).some((status) => status.connection !== "live"),
      "a status other than live",
      5000,
    ).catch(() => {});
    record(
      "left live within 5 s of the server dying",
      y.statuses.slice(before).some((status) => status.connection !== "live"),
    );
  },
  { only: ["swift"], test: { todo: "AXTON-34 item 5: a failed socket never clears live" } },
);

/** What `promise` settled with, or "still waiting" after `ms`. */
async function within(promise, ms) {
  let timer;
  const waiting = new Promise((resolve) => (timer = setTimeout(() => resolve("still waiting"), ms)));
  try {
    return await Promise.race([promise, waiting]);
  } finally {
    clearTimeout(timer);
  }
}
/** The code `op` failed with within 10 s: never a wait for a refused connection. */
async function refusal(driver, op) {
  const answer = await within(driver.outcome(op), 10000);
  return answer === "still waiting" ? answer : answer.ok ? "succeeded" : answer.error.code;
}

scenario(
  "a refused Store: bootstrap throws the server's refusal instead of waiting",
  [
    ["a Stream that is not this user's", "stream.forbidden"],
    ["again, at once", "stream.forbidden"],
    ["a Store another user's session claimed", "store.binding"],
  ],
  async (c, record) => {
    const x = await c.open(undefined, { stream: "User:other-user" });
    record("a Stream that is not this user's", await refusal(x, "bootstrap"));
    record("again, at once", await refusal(x, "bootstrap"));
    // Connecting binds the file's Store to this user; its first pull is held,
    // so nothing is loaded before the process ends.
    const path = join(c.dir, "claimed.sqlite");
    const stores = await c.backend.call("stores");
    const pull = c.proxy.holdRequest((exchange) => exchange.path.endsWith("/sync/pull"));
    const y = await c.open(undefined, { path });
    // Never answered: the process is killed while it waits.
    y.outcome("bootstrap").catch(() => {});
    await pull.arrived;
    await until(async () => (await c.backend.call("stores")) === stores + 1, "the Store bound");
    await y.kill();
    // Another user signs in on the same file.
    const z = await c.open(undefined, { path, credentialFile: undefined, token: "other-user.1" });
    record("a Store another user's session claimed", await refusal(z, "bootstrap"));
  },
);

// The gate's probe: the refusal first comes back on a Query while the
// handshake is still out and a Bootstrap waits. The direct call stops the
// connection as the lanes would, so the Bootstrap does not wait for ever.
scenario(
  "a refusal that first comes back on a Query fails the waiting bootstrap",
  [
    ["the Query", "failed"],
    ["the waiting bootstrap", "stream.forbidden"],
    ["again, at once", "stream.forbidden"],
  ],
  async (c, record) => {
    const handshake = c.proxy.holdRequest((exchange) => exchange.path.endsWith("/sync/handshake"));
    const x = await c.open(undefined, { stream: "User:other-user" });
    await handshake.arrived;
    const waiting = x.outcome("bootstrap");
    const found = await within(x.outcome("find", { key: "entry-1" }), 10000);
    record("the Query", found === "still waiting" ? found : found.ok ? "succeeded" : "failed");
    const answer = await within(waiting, 10000);
    record(
      "the waiting bootstrap",
      answer === "still waiting" ? answer : answer.ok ? "succeeded" : answer.error.code,
    );
    record("again, at once", await refusal(x, "bootstrap"));
    handshake.release();
  },
);
