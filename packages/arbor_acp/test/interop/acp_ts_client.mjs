// TypeScript ACP client for interop testing against an ExMCP ACP agent.
// Spawns the agent process, runs initialize/session/prompt, and prints JSON.
import { spawn } from "node:child_process";
import { Readable, Writable } from "node:stream";
import * as acp from "@agentclientprotocol/sdk";

const agentCommand = process.argv[2];
const agentArgs = process.argv.slice(3);

if (!agentCommand) {
  process.stderr.write(
    JSON.stringify({ error: "Usage: node acp_ts_client.mjs <command> [args...]" }) +
      "\n",
  );
  process.exit(1);
}

const results = {
  connected: false,
  success: false,
  updates: [],
  text: "",
};

const { methods } = acp;

const app = acp
  .client({ name: "ts-acp-test-client" })
  .onRequest(methods.client.session.requestPermission, ({ params }) => {
    const option =
      params.options.find((item) => item.kind === "allow_once") ?? params.options[0];

    return {
      outcome: option
        ? { outcome: "selected", optionId: option.optionId }
        : { outcome: "cancelled" },
    };
  })
  .onNotification(methods.client.session.update, ({ params }) => {
    results.updates.push(params.update.sessionUpdate);

    if (
      params.update.sessionUpdate === "agent_message_chunk" &&
      params.update.content?.type === "text"
    ) {
      results.text += params.update.content.text;
    }
  })
  .onRequest(methods.client.fs.readTextFile, () => ({ content: "mock file content" }))
  .onRequest(methods.client.fs.writeTextFile, () => ({}));

const agentProcess = spawn(agentCommand, agentArgs, {
  stdio: ["pipe", "pipe", "pipe"],
});

agentProcess.stderr.on("data", (chunk) => {
  process.stderr.write(chunk);
});

const stream = acp.ndJsonStream(
  Writable.toWeb(agentProcess.stdin),
  Readable.toWeb(agentProcess.stdout),
);
const connection = app.connect(stream);
const agent = connection.agent;

try {
  const initResult = await agent.request(methods.agent.initialize, {
    protocolVersion: acp.PROTOCOL_VERSION,
    clientInfo: { name: "ts-acp-test-client", version: "1.0.0" },
    clientCapabilities: {
      fs: {
        readTextFile: true,
        writeTextFile: true,
      },
    },
  });

  results.connected = true;
  results.protocolVersion = initResult.protocolVersion;

  const sessionResult = await agent.request(methods.agent.session.new, {
    cwd: process.cwd(),
    mcpServers: [],
  });
  results.sessionId = sessionResult.sessionId;

  const listResult = await agent.request(methods.agent.session.list, { cwd: process.cwd() });
  results.sessions = listResult.sessions?.map((session) => session.sessionId) ?? [];

  const promptResult = await agent.request(methods.agent.session.prompt, {
    sessionId: sessionResult.sessionId,
    prompt: [{ type: "text", text: "hello from TypeScript client" }],
  });
  results.stopReason = promptResult.stopReason;

  await agent.request(methods.agent.session.close, { sessionId: sessionResult.sessionId });

  results.success =
    results.connected &&
    results.stopReason === "end_turn" &&
    results.text.includes("ExMCP ACP agent");
} catch (error) {
  results.error = error?.message ?? String(error);
} finally {
  agentProcess.stdin.end();
  await Promise.race([
    new Promise((resolve) => agentProcess.once("exit", resolve)),
    new Promise((resolve) => setTimeout(resolve, 2_000)),
  ]);

  if (agentProcess.exitCode === null) {
    agentProcess.kill();
  }
}

process.stderr.write(JSON.stringify(results) + "\n");
process.exit(results.success ? 0 : 1);
