// Everything-style TypeScript ACP agent for ExMCP interop testing.
import * as acp from "@agentclientprotocol/sdk";
import { randomUUID } from "node:crypto";
import { Readable, Writable } from "node:stream";

const UPDATED_AT = "2026-05-29T00:00:00Z";
const README_PATH = new URL("../../README.md", import.meta.url).pathname;
const WRITE_PATH = new URL("../../tmp/acp_everything.txt", import.meta.url).pathname;

const { methods } = acp;
const sessions = new Map();
const state = {
  modeId: "code",
  model: "fast",
  autoRetry: false,
  supportsBooleanConfig: false,
  supportsNotices: false,
  supportsCompaction: false,
};

const app = acp
  .agent({ name: "ts-acp-everything-agent" })
  .onRequest(methods.agent.initialize, ({ params }) => {
    state.supportsBooleanConfig =
      params.clientCapabilities?.session?.configOptions?.boolean != null;
    state.supportsNotices = params.clientCapabilities?.session?.notices != null;
    state.supportsCompaction = params.clientCapabilities?.session?.compaction != null;

    return {
      protocolVersion: acp.PROTOCOL_VERSION,
      agentInfo: { name: "ts-acp-everything-agent", version: "1.0.0" },
      agentCapabilities: {
        auth: { logout: {} },
        loadSession: true,
        promptCapabilities: {
          audio: true,
          embeddedContext: true,
          image: true,
        },
        sessionCapabilities: {
          list: {},
          resume: {},
          close: {},
          delete: {},
        },
      },
      authMethods: [
        {
          id: "agent",
          name: "Agent-managed auth",
          description: "Interop auth method handled by the test agent",
        },
      ],
    };
  })
  .onRequest(methods.agent.authenticate, ({ params }) => {
    if (params.methodId !== "agent") {
      throw new Error(`unknown auth method: ${params.methodId}`);
    }
    return {};
  })
  .onRequest(methods.agent.logout, () => ({}))
  .onRequest(methods.agent.session.new, ({ params }) => {
    const sessionId = `sess_ts_everything_${randomUUID()}`;
    sessions.set(sessionId, {
      sessionId,
      cwd: params.cwd,
      title: "TypeScript ACP everything session",
      updatedAt: UPDATED_AT,
    });

    return {
      sessionId,
      ...sessionState(),
    };
  })
  .onRequest(methods.agent.session.load, async ({ params, client }) => {
    ensureSession(params.sessionId, params.cwd);
    await sendLoadedHistory(client, params.sessionId);
    return sessionState();
  })
  .onRequest(methods.agent.session.resume, ({ params }) => {
    ensureSession(params.sessionId, params.cwd);
    return sessionState();
  })
  .onRequest(methods.agent.session.list, () => ({
    sessions: Array.from(sessions.values()).map(
      ({ sessionId, cwd, title, updatedAt }) => ({ sessionId, cwd, title, updatedAt }),
    ),
  }))
  .onRequest(methods.agent.session.close, ({ params }) => {
    sessions.delete(params.sessionId);
    return {};
  })
  .onRequest(methods.agent.session.delete, ({ params }) => {
    sessions.delete(params.sessionId);
    return {};
  })
  .onRequest(methods.agent.session.setMode, async ({ params, client }) => {
    state.modeId = params.modeId;
    await client.notify(methods.client.session.update, {
      sessionId: params.sessionId,
      update: { sessionUpdate: "current_mode_update", currentModeId: state.modeId },
    });
    return {};
  })
  .onRequest(methods.agent.session.setConfigOption, async ({ params, client }) => {
    if (params.configId === "model") {
      state.model = params.value;
    } else if (
      params.configId === "auto_retry" &&
      params.type === "boolean" &&
      typeof params.value === "boolean" &&
      state.supportsBooleanConfig
    ) {
      state.autoRetry = params.value;
    } else {
      throw new Error(`unknown or unsupported config option: ${params.configId}`);
    }

    const options = configOptions();

    await client.notify(methods.client.session.update, {
      sessionId: params.sessionId,
      update: { sessionUpdate: "config_option_update", configOptions: options },
    });

    return { configOptions: options };
  })
  .onRequest(methods.agent.session.prompt, async ({ params, client }) => {
    const text = params.prompt
      .filter((block) => block.type === "text")
      .map((block) => block.text)
      .join("");

    if (text.includes("cancel-me")) {
      await client.notify(methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "waiting for cancel" },
        },
      });

      return new Promise((resolve) => {
        const session = ensureSession(params.sessionId, process.cwd());
        session.cancelPrompt = () => resolve({ stopReason: "cancelled" });
      });
    }

    await sendEverythingTurn(client, params.sessionId, text);
    return { stopReason: "end_turn" };
  })
  .onNotification(methods.agent.session.cancel, ({ params }) => {
    const session = sessions.get(params.sessionId);
    session?.cancelPrompt?.();
    if (session) {
      session.cancelPrompt = null;
    }
  });

function ensureSession(sessionId, cwd) {
  if (!sessions.has(sessionId)) {
    sessions.set(sessionId, {
      sessionId,
      cwd,
      title: "TypeScript ACP everything session",
      updatedAt: UPDATED_AT,
    });
  }

  return sessions.get(sessionId);
}

async function sendLoadedHistory(client, sessionId) {
  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "user_message_chunk",
      content: { type: "text", text: "loaded user message" },
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: "loaded agent message" },
    },
  });
}

async function sendEverythingTurn(client, sessionId, text) {
  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "user_message_chunk",
      content: { type: "text", text },
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "agent_thought_chunk",
      content: { type: "text", text: "thinking from TypeScript" },
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "plan",
      entries: [
        { content: "Inspect request", priority: "high", status: "completed" },
        { content: "Exercise client APIs", priority: "high", status: "in_progress" },
      ],
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "available_commands_update",
      availableCommands: [
        { name: "test", description: "Run the ACP everything fixture" },
      ],
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: { sessionUpdate: "current_mode_update", currentModeId: state.modeId },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "config_option_update",
      configOptions: configOptions(),
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "session_info_update",
      title: "TypeScript ACP everything prompt",
      updatedAt: UPDATED_AT,
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "tool_call",
      toolCallId: "tool_ts_1",
      title: "Read interop file",
      kind: "read",
      status: "pending",
      locations: [{ path: README_PATH, line: 1 }],
      rawInput: { path: README_PATH },
    },
  });

  const permission = await client.request(methods.client.session.requestPermission, {
    sessionId,
    toolCall: {
      toolCallId: "tool_ts_1",
      title: "Read interop file",
      kind: "read",
      status: "pending",
      locations: [{ path: README_PATH }],
      rawInput: { path: README_PATH },
    },
    options: [{ kind: "allow_once", name: "Allow once", optionId: "allow" }],
  });

  const read = await client.request(methods.client.fs.readTextFile, {
    sessionId,
    path: README_PATH,
    line: 1,
    limit: 20,
  });

  await client.request(methods.client.fs.writeTextFile, {
    sessionId,
    path: WRITE_PATH,
    content: "updated",
  });

  const terminal = await client.createTerminal({
    sessionId,
    command: "echo",
    args: ["hello"],
    cwd: process.cwd(),
  });

  const terminalOutput = await terminal.currentOutput();
  await terminal.waitForExit();
  await terminal.kill();
  await terminal.release();

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "tool_call_update",
      toolCallId: "tool_ts_1",
      status: "completed",
      content: [
        {
          type: "content",
          content: { type: "text", text: read.content },
        },
        {
          type: "terminal",
          terminalId: terminal.id,
        },
      ],
      rawOutput: { permission, terminalOutput },
    },
  });

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "usage_update",
      used: 42,
      size: 100,
    },
  });

  // Opt-in updates: agents MUST only send these when the client advertised
  // the matching clientCapabilities.session entry.
  if (state.supportsNotices) {
    await client.notify(methods.client.session.update, {
      sessionId,
      update: {
        sessionUpdate: "notice",
        severity: "warning",
        title: "TypeScript notice",
        description: "Sent because the client advertised notices",
      },
    });
  }

  if (state.supportsCompaction) {
    await client.notify(methods.client.session.update, {
      sessionId,
      update: {
        sessionUpdate: "compaction_update",
        compactionId: "compact_ts_1",
        status: "in_progress",
      },
    });

    await client.notify(methods.client.session.update, {
      sessionId,
      update: {
        sessionUpdate: "compaction_summary_chunk",
        compactionId: "compact_ts_1",
        content: { type: "text", text: "TypeScript compaction summary" },
      },
    });

    await client.notify(methods.client.session.update, {
      sessionId,
      update: {
        sessionUpdate: "compaction_update",
        compactionId: "compact_ts_1",
        status: "completed",
      },
    });
  }

  await client.notify(methods.client.session.update, {
    sessionId,
    update: {
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: "Hello from TypeScript everything agent" },
    },
  });
}

function sessionState() {
  return {
    modes: {
      availableModes: [
        { id: "code", name: "Code", description: "Make code changes" },
        { id: "plan", name: "Plan", description: "Plan before editing" },
      ],
      currentModeId: state.modeId,
    },
    configOptions: configOptions(),
  };
}

function configOptions() {
  const options = [
    {
      id: "model",
      name: "Model",
      category: "model",
      type: "select",
      currentValue: state.model,
      options: [
        { value: "fast", name: "Fast" },
        { value: "deep", name: "Deep" },
      ],
    },
  ];

  if (state.supportsBooleanConfig) {
    options.push({
      id: "auto_retry",
      name: "Auto retry",
      category: "model_config",
      type: "boolean",
      currentValue: state.autoRetry,
    });
  }

  return options;
}

const output = Writable.toWeb(process.stdout);
const input = Readable.toWeb(process.stdin);

app.connect(acp.ndJsonStream(output, input));
