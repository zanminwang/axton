// Drives client processes and a killable server for clients.test.mjs.
import { fork, spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { join } from "node:path";

const here = new URL(".", import.meta.url).pathname;

/** The clients every scenario runs against. Swift needs macOS. */
export function clients() {
  const list = [
    {
      name: "typescript",
      command: [process.execPath, [join(here, "ts-driver.mts")]],
    },
  ];
  if (process.platform === "darwin") {
    const bin = process.env.AXTON_SWIFT_BIN;
    if (!bin) throw Error("Swift must participate on macOS: set AXTON_SWIFT_BIN");
    list.push({
      name: "swift",
      command: [join(bin, "axton-swift-round-trip"), ["serve"]],
    });
  }
  return list;
}

/** Poll `predicate` until it holds. */
export async function until(predicate, label, timeout = 20000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  throw Error(`Timed out waiting for ${label}`);
}

/**
 * The round-trip backend in a child process on a fixed port. `kill()` is
 * SIGKILL; `start()` again brings it back on the same port and database.
 */
export async function server({ port, credentialFile }) {
  let child;
  let next = 0;
  const waiting = new Map();
  let generation = 1;
  const handle = {
    url: `http://127.0.0.1:${port}`,
    async start(fresh = false) {
      child = fork(join(here, "server.mts"), [], {
        env: {
          ...process.env,
          PORT: String(port),
          AXTON_FRESH: fresh ? "1" : "0",
          AXTON_CREDENTIAL_FILE: credentialFile,
          AXTON_CREDENTIAL_GENERATION: String(generation),
        },
        stdio: ["ignore", "inherit", "inherit", "ipc"],
      });
      const exited = once(child, "exit");
      child.on("message", (message) => {
        const pending = waiting.get(message.id);
        if (!pending) return;
        waiting.delete(message.id);
        if (message.ok) pending.resolve(message.value);
        else pending.reject(Error(message.error));
      });
      const [ready] = await Promise.race([
        once(child, "message"),
        exited.then(([code]) => {
          throw Error(`server exited (${code}) before it was ready`);
        }),
      ]);
      generation = ready.generation;
    },
    call(op, args = {}) {
      const id = ++next;
      child.send({ id, op, ...args });
      return new Promise((resolve, reject) =>
        waiting.set(id, { resolve, reject }),
      );
    },
    async rotate() {
      generation = await handle.call("rotate");
      return generation;
    },
    async kill() {
      const exited = once(child, "exit");
      child.kill("SIGKILL");
      await exited;
      for (const pending of waiting.values())
        pending.reject(Error("server killed"));
      waiting.clear();
    },
    async stop() {
      if (child.exitCode !== null || child.signalCode !== null) return;
      const exited = once(child, "exit");
      await handle.call("close").catch(() => {});
      await exited;
    },
  };
  return handle;
}

/** One client process speaking the JSON-lines protocol. */
export async function driver(client, label = client.name) {
  const [command, args] = client.command;
  const child = spawn(command, args, {
    stdio: ["pipe", "pipe", "pipe"],
    env: process.env,
  });
  let stderr = "";
  child.stderr.on("data", (chunk) => (stderr += chunk));
  const exited = once(child, "exit");
  const waiting = new Map();
  const events = [];
  let next = 0;
  let ready;
  const readyOnce = new Promise((resolve) => (ready = resolve));
  createInterface({ input: child.stdout }).on("line", (line) => {
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      return;
    }
    if (message.event === "ready") return ready();
    if (message.event) return events.push(message);
    const pending = waiting.get(message.id);
    if (!pending) return;
    waiting.delete(message.id);
    pending.resolve(message);
  });
  await Promise.race([
    readyOnce,
    exited.then(([code]) => {
      throw Error(`${label} exited (${code}) before ready: ${stderr}`);
    }),
  ]);
  const raw = (op, args = {}) => {
    const id = ++next;
    child.stdin.write(`${JSON.stringify({ id, op, ...args })}\n`);
    return new Promise((resolve, reject) => {
      waiting.set(id, { resolve });
      exited.then(([code, signal]) =>
        reject(Error(`${label} exited (${code ?? signal}) during ${op}: ${stderr}`)),
      );
    });
  };
  return {
    label,
    events,
    /** The value, or throws with the driver's error. */
    async op(op, args) {
      const answer = await raw(op, args);
      if (answer.ok) return answer.value;
      const error = Error(`${label} ${op}: ${JSON.stringify(answer.error)}`);
      error.answer = answer.error;
      throw error;
    },
    /** `{ok, value}` or `{ok: false, error}` as the driver answered. */
    outcome: raw,
    /** The latest `rows` event's rows. */
    get rows() {
      return events.filter((event) => event.event === "rows").at(-1)?.rows;
    },
    get statuses() {
      return events.filter((event) => event.event === "status");
    },
    /** End the process abruptly: nothing it has not committed survives. */
    async kill() {
      child.kill("SIGKILL");
      await exited;
    },
    async close() {
      if (child.exitCode !== null || child.signalCode !== null) return;
      await raw("close").catch(() => {});
      child.stdin.end();
      await exited;
    },
  };
}
