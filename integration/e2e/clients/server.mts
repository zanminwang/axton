// The round-trip fixture backend as a process of its own, so a test can kill
// it with SIGKILL and start it again on the same port. Forked by harness.mjs;
// controlled over the IPC channel: {id, op, ...} -> {id, ok, value | error}.
//
// Auth is the real admission path: a credential is `<viewer>.<generation>`,
// and only the current generation is admitted (anything else answers 401).
// `rotate` starts a new generation and writes its credential to the
// credential file, which is what a client's refresh reads.
import { writeFile } from "node:fs/promises";
import { createExample } from "../fixtures/round-trip/server.mts";

const port = Number(process.env.PORT ?? 0);
const credentialFile = process.env.AXTON_CREDENTIAL_FILE!;
const viewer = "demo-user";
// A second signed-in user, for a Store that belongs to someone else.
const viewers = [viewer, "other-user"];
let generation = Number(process.env.AXTON_CREDENTIAL_GENERATION ?? 1);
const refused: string[] = [];

const app = await createExample({
  authenticate: (request) => {
    const header = request.headers.authorization;
    const credential =
      typeof header === "string" && header.startsWith("Bearer ")
        ? header.slice("Bearer ".length).trim()
        : "";
    const signedIn = viewers.find((v) => credential === `${v}.${generation}`);
    if (signedIn) return signedIn;
    refused.push(credential);
    return null;
  },
});
await writeFile(credentialFile, `${viewer}.${generation}\n`);
if (process.env.AXTON_FRESH === "1") {
  // Tables first, then an empty database with only the seeded entry-1.
  await app.initialize();
  await app.reset();
  await app.initialize();
}
const server = await app.listen(port);

const ops: Record<string, (message: any) => Promise<unknown> | unknown> = {
  async entry({ key }) {
    return (await app.db.entry.findUnique({ where: { id: key } })) ?? null;
  },
  handlerCalls: () => app.handlerCalls,
  contentions: () => app.contentions,
  conflict({ on }) {
    app.conflict(on);
    return null;
  },
  /** How many Stores the server has bound to a principal. */
  async stores() {
    const [{ n }] = await app.db.$queryRawUnsafe<{ n: number }[]>(
      "SELECT count(*)::int AS n FROM axton_store",
    );
    return n;
  },
  refused: () => refused,
  async rotate() {
    generation += 1;
    await writeFile(credentialFile, `${viewer}.${generation}\n`);
    return generation;
  },
  async close() {
    await app.close();
    setImmediate(() => process.exit(0));
    return null;
  },
};

process.on("message", async (message: any) => {
  try {
    const value = await ops[message.op]!(message);
    process.send!({ id: message.id, ok: true, value });
  } catch (error) {
    process.send!({ id: message.id, ok: false, error: String(error) });
  }
});
process.send!({ ready: server.url, generation });
