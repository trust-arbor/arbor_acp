// Minimal TypeScript ACP agent for interop testing.
// Streams text over session/update, then returns a prompt stop reason.
import * as acp from "@agentclientprotocol/sdk";
import { randomUUID } from "node:crypto";
import { Readable, Writable } from "node:stream";

const { methods } = acp;
const sessions = new Map();

const app = acp
  .agent({ name: "ts-acp-test-agent" })
  .onRequest(methods.agent.initialize, () => ({
    protocolVersion: acp.PROTOCOL_VERSION,
    agentCapabilities: {
      loadSession: false,
      sessionCapabilities: {
        list: {},
        close: {},
      },
    },
  }))
  .onRequest(methods.agent.session.new, ({ params }) => {
    const sessionId = `sess_ts_${randomUUID()}`;
    sessions.set(sessionId, { cwd: params.cwd ?? null });
    return { sessionId };
  })
  .onRequest(methods.agent.session.list, () => ({
    sessions: Array.from(sessions.entries()).map(([sessionId, session]) => ({
      sessionId,
      cwd: session.cwd,
      title: "TypeScript ACP interop session",
    })),
  }))
  .onRequest(methods.agent.session.close, ({ params }) => {
    sessions.delete(params.sessionId);
    return {};
  })
  .onRequest(methods.agent.authenticate, () => ({}))
  .onRequest(methods.agent.session.prompt, async ({ params, client }) => {
    const text = params.prompt
      .filter((block) => block.type === "text")
      .map((block) => block.text)
      .join("");

    await client.notify(methods.client.session.update, {
      sessionId: params.sessionId,
      update: {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Hello from " },
      },
    });

    await client.notify(methods.client.session.update, {
      sessionId: params.sessionId,
      update: {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: `TypeScript ACP agent: ${text}` },
      },
    });

    return { stopReason: "end_turn" };
  })
  .onNotification(methods.agent.session.cancel, () => {});

const output = Writable.toWeb(process.stdout);
const input = Readable.toWeb(process.stdin);

app.connect(acp.ndJsonStream(output, input));
