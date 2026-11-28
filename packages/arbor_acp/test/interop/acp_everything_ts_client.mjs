// Everything-style TypeScript ACP client for interop testing against ExMCP agents.
import { spawn } from "node:child_process";
import { Readable, Writable } from "node:stream";
import * as acp from "@agentclientprotocol/sdk";

const agentCommand = process.argv[2];
const agentArgs = process.argv.slice(3);

if (!agentCommand) {
  process.stderr.write(
    JSON.stringify({
      error: "Usage: node acp_everything_ts_client.mjs <command> [args...]",
    }) + "\n",
  );
  process.exit(1);
}

const results = {
  connected: false,
  success: false,
  updates: [],
  text: "",
  clientRequests: [],
  lifecycle: [],
};

const { methods } = acp;

function record(method, response) {
  return (context) => {
    results.clientRequests.push(method);
    return typeof response === "function" ? response(context) : response;
  };
}

const app = acp
  .client({ name: "ts-acp-everything-client" })
  .onRequest(
    methods.client.session.requestPermission,
    record(methods.client.session.requestPermission, ({ params }) => {
      const option =
        params.options.find((item) => item.kind === "allow_once") ?? params.options[0];

      return {
        outcome: option
          ? { outcome: "selected", optionId: option.optionId }
          : { outcome: "cancelled" },
      };
    }),
  )
  .onNotification(methods.client.session.update, ({ params }) => {
    results.updates.push(params.update.sessionUpdate);

    if (
      params.update.sessionUpdate === "agent_message_chunk" &&
      params.update.content?.type === "text"
    ) {
      results.text += params.update.content.text;
    }
  })
  .onRequest(
    methods.client.fs.readTextFile,
    record(methods.client.fs.readTextFile, ({ params }) => ({
      content: `mock file content for ${params.path}`,
    })),
  )
  .onRequest(methods.client.fs.writeTextFile, record(methods.client.fs.writeTextFile, {}))
  .onRequest(
    methods.client.terminal.create,
    record(methods.client.terminal.create, { terminalId: "term_ts_everything" }),
  )
  .onRequest(
    methods.client.terminal.output,
    record(methods.client.terminal.output, {
      output: "terminal output from TypeScript client",
      truncated: false,
      exitStatus: { exitCode: 0 },
    }),
  )
  .onRequest(
    methods.client.terminal.waitForExit,
    record(methods.client.terminal.waitForExit, { exitCode: 0 }),
  )
  .onRequest(methods.client.terminal.kill, record(methods.client.terminal.kill, {}))
  .onRequest(methods.client.terminal.release, record(methods.client.terminal.release, {}));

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
    clientInfo: { name: "ts-acp-everything-client", version: "1.0.0" },
    clientCapabilities: {
      fs: {
        readTextFile: true,
        writeTextFile: true,
      },
      terminal: true,
      session: {
        configOptions: {
          boolean: {},
        },
        notices: {},
        compaction: {},
      },
    },
  });

  results.connected = true;
  results.protocolVersion = initResult.protocolVersion;
  results.lifecycle.push("initialize");

  await agent.request(methods.agent.authenticate, { methodId: "agent" });
  results.lifecycle.push("authenticate");

  const sessionResult = await agent.request(methods.agent.session.new, {
    cwd: process.cwd(),
    mcpServers: [],
  });
  results.sessionId = sessionResult.sessionId;
  results.modes = sessionResult.modes?.availableModes?.map((mode) => mode.id) ?? [];
  results.configOptions =
    sessionResult.configOptions?.map((option) => option.id) ?? [];
  results.booleanConfigBefore =
    sessionResult.configOptions?.find((option) => option.id === "auto_retry")
      ?.currentValue ?? null;
  results.lifecycle.push("session/new");

  await agent.request(methods.agent.session.load, {
    sessionId: sessionResult.sessionId,
    cwd: process.cwd(),
    mcpServers: [],
  });
  results.lifecycle.push("session/load");

  await agent.request(methods.agent.session.resume, {
    sessionId: sessionResult.sessionId,
    cwd: process.cwd(),
    mcpServers: [],
  });
  results.lifecycle.push("session/resume");

  const listResult = await agent.request(methods.agent.session.list, { cwd: process.cwd() });
  results.sessions = listResult.sessions?.map((session) => session.sessionId) ?? [];
  results.lifecycle.push("session/list");

  await agent.request(methods.agent.session.setMode, {
    sessionId: sessionResult.sessionId,
    modeId: "plan",
  });
  results.lifecycle.push("session/set_mode");

  const configResult = await agent.request(methods.agent.session.setConfigOption, {
    sessionId: sessionResult.sessionId,
    configId: "model",
    value: "deep",
  });
  results.configAfterSet =
    configResult.configOptions?.find((option) => option.id === "model")
      ?.currentValue ?? null;

  const booleanConfigResult = await agent.request(methods.agent.session.setConfigOption, {
    sessionId: sessionResult.sessionId,
    configId: "auto_retry",
    type: "boolean",
    value: true,
  });
  results.booleanConfigAfterSet =
    booleanConfigResult.configOptions?.find((option) => option.id === "auto_retry")
      ?.currentValue ?? null;
  results.lifecycle.push("session/set_config_option");

  const promptResult = await agent.request(methods.agent.session.prompt, {
    sessionId: sessionResult.sessionId,
    prompt: [
      { type: "text", text: "hello from TypeScript everything client" },
      {
        type: "image",
        mimeType: "image/png",
        data: "aW1hZ2U=",
      },
      {
        type: "audio",
        mimeType: "audio/wav",
        data: "YXVkaW8=",
      },
      {
        type: "resource_link",
        uri: "file:///README.md",
        name: "README.md",
      },
      {
        type: "resource",
        resource: {
          uri: "file:///inline.txt",
          mimeType: "text/plain",
          text: "inline resource",
        },
      },
    ],
  });
  results.stopReason = promptResult.stopReason;
  results.lifecycle.push("session/prompt");

  const cancelPrompt = agent.request(methods.agent.session.prompt, {
    sessionId: sessionResult.sessionId,
    prompt: [{ type: "text", text: "cancel-me" }],
  });
  await new Promise((resolve) => setTimeout(resolve, 25));
  await agent.notify(methods.agent.session.cancel, { sessionId: sessionResult.sessionId });
  const cancelResult = await cancelPrompt;
  results.cancelStopReason = cancelResult.stopReason;
  results.lifecycle.push("session/cancel");

  await agent.request(methods.agent.session.close, { sessionId: sessionResult.sessionId });
  results.lifecycle.push("session/close");

  await agent.request(methods.agent.session.delete, { sessionId: sessionResult.sessionId });
  results.lifecycle.push("session/delete");

  await agent.request(methods.agent.logout, {});
  results.lifecycle.push("logout");

  const expectedUpdates = [
    "user_message_chunk",
    "agent_message_chunk",
    "agent_thought_chunk",
    "tool_call",
    "tool_call_update",
    "plan",
    "available_commands_update",
    "current_mode_update",
    "config_option_update",
    "session_info_update",
    "usage_update",
    "notice",
    "compaction_update",
    "compaction_summary_chunk",
  ];

  const expectedClientRequests = [
    "session/request_permission",
    "fs/read_text_file",
    "fs/write_text_file",
    "terminal/create",
    "terminal/output",
    "terminal/wait_for_exit",
    "terminal/kill",
    "terminal/release",
  ];

  results.success =
    results.connected &&
    results.stopReason === "end_turn" &&
    results.cancelStopReason === "cancelled" &&
    results.configOptions.includes("auto_retry") &&
    results.booleanConfigBefore === false &&
    results.booleanConfigAfterSet === true &&
    expectedUpdates.every((type) => results.updates.includes(type)) &&
    expectedClientRequests.every((method) => results.clientRequests.includes(method)) &&
    results.sessions.includes(results.sessionId) &&
    results.text.includes("ExMCP everything agent");
} catch (error) {
  results.error = error?.stack ?? error?.message ?? String(error);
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
