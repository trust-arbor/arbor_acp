// Dual-version TypeScript ACP agent for the draft-v2 routing guard.
// The SDK routes each connection to the v1 or the draft-v2 app from the
// protocolVersion in `initialize`. ArborACP speaks v1 only, so the interop
// suite asserts that it lands on the v1 app. SDK 2.x no longer ships the
// example agent this replaces.
import * as v1 from "@agentclientprotocol/sdk";
import * as v2 from "@agentclientprotocol/sdk/experimental/v2";
import { randomUUID } from "node:crypto";
import { Readable, Writable } from "node:stream";

const v1Sessions = new Set();
const v1Agent = v1
  .agent({ name: "dual-version-v1" })
  .onRequest(v1.methods.agent.initialize, () => ({
    protocolVersion: v1.PROTOCOL_VERSION,
    agentCapabilities: { loadSession: false },
  }))
  .onRequest(v1.methods.agent.session.new, () => {
    const sessionId = randomUUID();
    v1Sessions.add(sessionId);
    return { sessionId };
  })
  .onRequest(v1.methods.agent.session.prompt, async ({ params, client }) => {
    if (!v1Sessions.has(params.sessionId)) {
      throw v1.RequestError.invalidParams(`Session ${params.sessionId} not found`);
    }

    await client.notify(v1.methods.client.session.update, {
      sessionId: params.sessionId,
      update: {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Hello from the v1 implementation." },
      },
    });

    return { stopReason: "end_turn" };
  })
  .onNotification(v1.methods.agent.session.cancel, () => {});

// A v1 client must never reach this app; it only has to exist for the router.
const v2Agent = v2
  .agent({ name: "dual-version-v2" })
  .onRequest(v2.methods.agent.initialize, () => ({
    protocolVersion: v2.PROTOCOL_VERSION,
    info: { name: "dual-version-agent", version: "1.0.0" },
    capabilities: { session: {} },
  }));

const output = Writable.toWeb(process.stdout);
const input = Readable.toWeb(process.stdin);

v2.agentProtocolRouter().withV1(v1Agent).withV2(v2Agent).connect(v1.ndJsonStream(output, input));
