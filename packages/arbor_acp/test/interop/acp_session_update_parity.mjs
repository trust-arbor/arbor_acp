// Feeds raw session/update frames to the official SDK's v1 client app
// and reports what its deserializer delivers to its session/update handler, so the
// interop suite can compare ArborACP's normalization with the SDK's tolerance.
//
// Usage: node acp_session_update_parity.mjs <fixtures.json>
// Each fixture is session/update params without `sessionId`, for example
// {"update": {...}, "_meta": {...}}. Prints {results, rejected}: one
// {delivered, params?} entry per fixture, with the params the SDK delivered
// minus `sessionId`, and the number of notifications it reported as invalid.
import * as acp from "@agentclientprotocol/sdk";
import { readFile } from "node:fs/promises";

const fixtures = JSON.parse(await readFile(process.argv[2], "utf8"));

// The SDK logs each notification it cannot deserialize; count them instead.
let rejected = 0;
const consoleError = console.error;
console.error = (message, ...rest) => {
  if (message === "Error handling notification") {
    rejected += 1;
  } else {
    consoleError(message, ...rest);
  }
};
const delivered = new Map();
let markerSeen;
const marker = new Promise((resolve) => {
  markerSeen = resolve;
});

const app = acp
  .client({ name: "ts-acp-parity-client" })
  .onNotification(acp.methods.client.session.update, ({ params }) => {
    const { sessionId, ...rest } = params;
    if (sessionId === "marker") {
      markerSeen();
    } else {
      delivered.set(sessionId, rest);
    }
  })
  .onRequest(acp.methods.client.session.requestPermission, () => ({
    outcome: { outcome: "cancelled" },
  }));

const agentToClient = new TransformStream();
const clientToAgent = new TransformStream();
clientToAgent.readable.pipeTo(new WritableStream()).catch(() => {});

app.connect(acp.ndJsonStream(clientToAgent.writable, agentToClient.readable));

const writer = agentToClient.writable.getWriter();
const encoder = new TextEncoder();

async function sendUpdate(sessionId, params) {
  const frame = { jsonrpc: "2.0", method: "session/update", params: { ...params, sessionId } };
  await writer.write(encoder.encode(JSON.stringify(frame) + "\n"));
}

for (const [index, params] of fixtures.entries()) {
  await sendUpdate(`fixture-${index}`, params);
}

// Notifications are handled in order, so the marker settles every fixture.
await sendUpdate("marker", {
  update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "marker" } },
});

const timedOut = await Promise.race([
  marker.then(() => false),
  new Promise((resolve) => setTimeout(() => resolve(true), 5_000)),
]);

if (timedOut) {
  process.stderr.write("marker update was not delivered\n");
  process.exit(1);
}

const results = fixtures.map((_update, index) => {
  const key = `fixture-${index}`;
  return delivered.has(key) ? { delivered: true, params: delivered.get(key) } : { delivered: false };
});

process.stdout.write(JSON.stringify({ results, rejected }) + "\n");
process.exit(0);
