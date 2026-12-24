# Changelog

## Unreleased

## 1.0.0-rc.8 — 2026-12-14

- Track ACP TypeScript SDK 2.16.0 (was 2.12.0) as the reviewed interoperability baseline. The optional `session/set_title` and `session/options` methods are now stable. ArborACP does not advertise either capability or send initial `configOptions`. The v1 draft drops rewind and moves token reporting from prompt responses to session updates. These draft features remain outside the supported surface. The stable v1 schema also adds the optional `auth/status` request and `auth/status_update` notification (behind the agent's `auth.status` capability), which ArborACP does not implement yet, and a `speed` config option category, which it already accepts because categories are open strings. It now also says that an agent MUST (was SHOULD) answer a cancelled prompt with the `cancelled` stop reason; see the fix below. The unstable schemas add quota status methods and the `-32003` quota-exceeded error code.
- Fix: `Arbor.ACP.Agent` answers a prompt the client cancelled with the `cancelled` stop reason in every case, as ACP v1 now requires. With a handler that implements `handle_cancel/3`, a prompt whose turn failed or timed out after the cancel, or whose handler process exited during `handle_cancel/3`, was answered with a JSON-RPC error, and a stop reason the handler gave after the cancel, such as `end_turn`, was sent as is. These now become `cancelled`; other fields of a response map, such as usage, are kept. Handlers without `handle_cancel/3` are unchanged. Also fixed: a prompt answered while its `handle_cancel/3` still ran kept that callback, so a `$/cancel_request` for its id, or a handler exit, answered the same id a second time with an error; and when the handler process exited during `handle_cancel/3`, the prompt stayed open and was answered again when it timed out.

## 1.0.0-rc.7 — 2026-12-03

- Fix: the client serves MCP-over-ACP requests that the agent sends while it handles the `session/new`, `session/load`, `session/resume` or `session/fork` call that declares the server. They were answered with `-32602` `"Unknown MCP server"` until that call returned, so an agent that connects its MCP servers during session setup, such as claude-agent-acp, could not use them. This follows the MCP-over-ACP RFD ("An agent may invoke tools or discover the server before returning the ACP session ID"). A request made during a load or resume belongs to that session. One made during `session/new` or `session/fork` has `session_id: nil` in the provider context and moves to the new session when the call succeeds. A failed setup, or a close of that session, answers it with the request-cancelled error. A load or resume that was closed before it returned serves nothing on the ids it reserved, and one that starts after the close serves its ids while the earlier call is still in flight. Reported and fixed by Akash Khan ([#34](https://github.com/trust-arbor/arbor_acp/issues/34), [#35](https://github.com/trust-arbor/arbor_acp/pull/35)).
- Fix: an MCP-over-ACP server id that a session owned when it was closed is no longer served again when the session is reopened while a `session/load` or `session/resume` from before the close is still in flight. The id stayed bound to the reopened session and answered requests, although the earlier call failed with `:mcp_server_id_in_use`. It now takes no request, and is released no later than when the last call from before the close finishes, unless a later load or resume declares it again. On the client this needed the agent to hand out the closed session's id again; on the agent side a resume without `mcpServers` was enough.
- **Contract:** `c:Arbor.ACP.Client.Handler.handle_mcp_request/4` and the context given to a module or pid provider may receive a `nil` session id, for a request made during `session/new` or `session/fork`. That callback keeps `nil` after the session opens.

## 1.0.0-rc.6 — 2026-11-29

- Require ArborRPC 1.0.0-rc.5. It fixes a child being closed with `{:cleanup_failed, :helper_failure, {:error, :backpressure}}` when the once-a-second helper heartbeat met a large write that was still draining, which sustained writes near the frame limit triggered within about a second. It also holds an agent back when its output outruns the reader, where 1.0.0-rc.4 closed the connection with `:queue_frame_limit` once more than 1,024 frames were waiting; a burst of session updates now arrives complete. See the ArborRPC changelog for the remaining changes.

- Add the optional `Arbor.ACP.Adapter` callback `fork_session/3`. `AdapterBridge` calls it in place of `fork_session/2` and passes the id of the `session/fork` request. It may return `{:pending, state}`, in which case the bridge sends nothing and the adapter answers the request later from `handle_adapter_message/2`. Adapters that only implement `fork_session/2` are unaffected.

- Track ACP TypeScript SDK 2.12.0 (was 1.9.0) as the reviewed interoperability baseline. No change to the ACP v1 wire behaviour was needed. In opt-in `compaction_update` and `compaction_summary_chunk` updates, a `resource_link` whose `size` is not a whole number now has that field removed, as the SDK does; previously any number was kept.

## 1.0.0-rc.5 — 2026-10-31

- Require the coordinated ArborRPC 1.0.0-rc.4 candidate.

- Report every dropped session update through telemetry. Listeners can opt into coalesced drop notices with `notify_update_drops: true`; handlers can implement `handle_session_updates_dropped/3`. Notices respect queue bounds and recover without another update.

- Request handlers may return `{:async, work, state}` to commit state before running cancellable work outside the handler mailbox. Timeouts, cancellation and connection shutdown stop that work and preserve one response per request.

- **Security:** `Arbor.ACP.AdapterSupport.WorkspacePath` fails closed when symlink resolution cannot finish (the depth cap or a loop). A 41-link chain that previously returned a half-resolved path under the root is now rejected by `within?/2` and `contained/2`.
- **Security:** `WorkspacePath.rm_within/2` reuses the path `contained/2` already validated and then, in one process, `cd -P`s from the resolved root through each ancestor with an lstat and inode check at every step before unlinking the basename there. A file or ancestor swapped for a symlink after the check is not followed. A refused or failed delete still returns `:ok` for callers, and now also logs a warning and emits `[:arbor_acp, :workspace_path, :rm_within, :failed]` with a workspace-relative path (or `"[outside]"`). A missing file is success. Control characters in the logged path are replaced.
- **Security / policy change:** `Arbor.ACP.Compat` refuses every HTTP redirect (`autoredirect: false` on GitHub adapter-head fetches and on every other compat request). `:httpc` is not allowed to replay a `GITHUB_TOKEN` Authorization header onto another origin. This includes same-host hops: a legitimate GitHub 301 or 307 now returns `{:http_error, status, reason}` instead of following `Location`. This includes legitimate same-host redirects; callers must supply the final URL.
- **Contract:** `:handler` MCP callbacks run concurrently with each other and with the client's other handler callbacks. The client handler has no stateful mode. A callback must return the handler state unchanged. A changed state is logged at error level and emitted as `[:arbor_acp, :mcp, :handler, :state_discarded]`; the MCP request is still answered and the change is discarded. `Client.disconnect/1` does not start a provider callback that has not already entered, including one waiting in the handler mailbox, and it still stops an in-flight module or `:handler` provider. A pid provider is left running. A provider callback that has not entered does not start after its session closes or its request is cancelled.
- **Contract:** A session close is a per-session epoch. A load, resume, or other call that reuses the session, including one that omits `mcpServers` or reserves no id, records the epoch when it starts and may restore the session only if that epoch is unchanged. A call that starts after the close is not failed by it. Calls that started before the close still fail with `mcp_server_id_in_use` and do not reopen the session, and their server ids stay reserved until each of them finishes. The close answers queued MCP requests immediately and stops a module or `:handler` provider that has already entered. A pid provider is left running. A late result is dropped, so the caller is not left waiting while a load still holds the server id.
- Fix: the AdapterBridge no longer crashes when `translate_outbound/2` answers `session/new`, `session/load` or `session/resume` with `:messages`, `:messages_and_write`, `:pending_and_write` or `:one_shot`. These forms leave the response to the adapter, which answers once the agent has set the session up; `{:ok, :skip, _}` is still answered with the synthesized session. The Pi adapter returns the first two when a setup cancels a running prompt.
- Fix: the AdapterBridge accepts every `translate_outbound/2` result form on the other routes the Pi adapter uses: `session/set_config_option` takes `:messages`, `:one_shot` and a bare `{:error, reason}`; `authenticate` takes `:pending_and_write`, `:messages_and_reply_and_write` and `:one_shot`; and `session/close`, `session/delete`, `session/set_mode`, `session/set_model` and `logout` take `:one_shot`. A contract test drives every form through every such route, with its write accepted and rejected.
- Fix: when the write accompanying a translation fails, the responses among its messages are still delivered: they answer other requests the adapter has already settled, such as prompts it cancelled. The notifications are still dropped with the write, and the request is answered with the write's error.
- **Behaviour change:** the AdapterBridge calls `outbound_write_failed/3` after any failed outbound write, not only `:pending_and_write`, so an adapter can stop tracking a request the bridge answered with the write's error. That includes `initialize` and the `session/list` route of adapters without `list_sessions/2`, whose failed writes previously skipped the callback.
- Fix: `session/list` through `translate_outbound/2` accepts every result form, with the session setups' rules: a write or other form without a result leaves the response to the adapter, and `{:ok, :skip, _}` is answered with an empty list.
- `outbound_write_failed/3` may return `{:write, iodata, state}`, on every failed-write path, `:pending_and_write` included. The AdapterBridge writes that small replacement in place of a client response it could not write, such as an error answer on the same native id, so an agent waiting on the answer (often with no timeout) is not left stranded. If the replacement cannot be written either, the native connection is broken and the bridge closes it.
- Fix: when the write for a client's response to an agent request fails, the AdapterBridge returns the error from `send_message/2` instead of pushing an error response under the response's id. Each side numbers its own requests, so that id could belong to one of the client's requests, which the error would then answer.
- **Behaviour change:** the AdapterBridge never answers a `{:ok, :pending, state}` translation itself. `session/set_mode`, `session/set_model`, `session/set_config_option`, `session/close`, `session/delete` and `logout` synthesized a success for it, although the behaviour docs say an adapter-managed `:pending` request is answered later by the adapter.
- Fix: `Arbor.ACP.Client` delivers `notice`, `compaction_update` and `compaction_summary_chunk` session updates to the handler and event listener when the application advertised `{}` for `clientCapabilities.session.notices` or `.compaction`. The client validated neither kind, so it rejected these updates as invalid and logged a warning, even after opting in. They are now validated the way the ACP SDK 1.9.0 v1 deserializer does it: an update whose required fields are missing or invalid is rejected; an invalid optional value (including the notification's `_meta`) is removed, and an invalid `summary` item is skipped, so one bad block does not lose a completed compaction. Without the matching capability the client drops them with a warning, because agents must not send them unadvertised. `Arbor.ACP.Types` documents the three update shapes and the client session capabilities.
- Fix: MCP-over-ACP notifications require the in-flight request's `:token`, so a closed session cannot notify a later request that reused its server and request ids. A module or `:handler` provider runs in its own process; `:handler_request_timeout` stops it and later handler work continues. A lifecycle call holds every server id it keeps or releases until it commits or aborts. `mcp_request/5` follows the `agentCapabilities` actually sent, including a `handle_initialize/3` override. An oversized provider result is answered with outer `-32603` `"MCP provider unavailable"`. A successful session result lists omitted ACP servers in `omittedMcpServers` and emits `[:arbor_acp, :mcp, :server, :omitted]`. Empty `name`, `serverId`, `requestId`, and `method` strings are accepted, matching the SDK schema.

### Added

- **UNSTABLE:** MCP-over-ACP on protocol version 1 (ACP SDK 1.9 v1). `Arbor.ACP.Agent.mcp_request/5` calls a `type: "acp"` server declared on the session. `Arbor.ACP.Client` registers a provider per server id, answers `mcp/message`, and `mcp_notify/5` sends notifications while that request is in flight. The client includes the server only when the agent advertised `mcpCapabilities.acp == true` and a provider is registered; otherwise the entry is omitted, listed on the session result as `omittedMcpServers`, and the session still opens. See [MCP-over-ACP](docs/MCP_OVER_ACP.md). Serving an Arbor MCP server through a provider is a follow-up.

## 1.0.0-rc.4 — 2026-10-26

- Require `arbor_rpc` 1.0.0-rc.3. Its `Subprocess.close/1` closes a child's stdin and waits `:eof_grace` before signalling it, and its C compiler is optional.
- **Security:** `Arbor.ACP.Registry` fetch no longer lets `:httpc` autoredirect. Cross-origin (and any other) 3xx hops are refused so Authorization and other request headers are not replayed onto a different origin, including an https-to-http downgrade. The refused location is returned without its userinfo, query or fragment.
- Fix: the AdapterBridge also accepts a bare `{:error, reason}` from `translate_outbound/2` on the session lifecycle path (`session/new`, `session/load`, `session/resume`), replying with a JSON-RPC error instead of crashing (follow-up to #12).
- Docs: ArborRPC releases after `1.0.0-rc.2` install without a C compiler, and starting an agent then fails with `:native_helper_unavailable`. The README, usage rules and guides now say so and recommend `config :arbor_rpc, native_helper: :required` for applications that launch agents.

## 1.0.0-rc.3 — 2026-10-22

- **Security:** `Arbor.ACP.AdapterSupport.WorkspacePath.canonical/1` now resolves symlinks before applying `..`, the way the kernel does. A path such as `<root>/link/../secret` where `link` points outside the workspace previously passed `within?/2` (and therefore the client's `fs/*` and `terminal/create` authorization) while the file actually opened lived outside the root.
- Fix: the AdapterBridge no longer crashes (taking the connection down) when an adapter's `translate_outbound/2` reports a failed check as `{:error, reason}` without its state; such results now produce a JSON-RPC error reply for `initialize`, `session/list` and the generic translation path (#7).
- Add `Arbor.ACP.Client.initialize_result/1` and `agent_meta/1`, exposing the agent's complete initialize result and its `_meta` object. Agents advertise extension capabilities in `_meta`; callers previously had to scrape the handshake to see them (closes the remaining gap from #6).

## 1.0.0-rc.2 — 2026-10-22

- **Security:** validate `Arbor.ACP.Registry.npx_command/1` npm package specifiers and separate them from `npx` flags with `--`, so a registry entry cannot inject `npx` options. An invalid specifier returns `{:error, :invalid_npx_package}`.
- Add generic, bidirectional ACP extension requests/notifications, optional handler callbacks, bounded monitored subscriptions and standard session/prompt metadata.
- Refresh published-RC installation guidance and consolidate current documentation.

## 1.0.0-rc.1 — 2026-10-08

- Preserve the peer result unchanged in `Client.prompt/4`. Add explicit
  `prompt_text/4` with a separate result/text envelope, a finite UTF-8 byte cap,
  truncation reporting and same-session overlap admission. Only collecting calls
  retain streamed text; existing callers using synthesized `result["text"]`
  must migrate to the convenience helper.
- Add `Client.with_connection/2,3` with finite startup/cleanup budgets,
  pre-work process registration, caller-death cleanup and retained callback
  outcomes when cleanup fails.
- Correct public protocol types to describe string-keyed JSON objects and give
  builders named return types; document typespec limitations for literal binary keys.

- Document Client/Agent as canonical entrypoints; root startup remains shorthand.
  Add Agent.stop/3 with a reason and finite timeout, preserving options-only stop.
- Ship agent usage rules in Hex archives and ExDoc, with downstream UsageRules
  setup guidance and API-reference validation through the existing docs gate.
- Return tagged operational Client/Agent status, with explicit `status!`
  variants. Add setter timeout options (30-second caller default); caller
  timeout and unavailable client become stable error tuples.
- Add `Client.stop/1,2,3` with one finite caller budget for cleanup and process
  termination. Preserve cleanup errors; disconnect retains the client process.
  Agent stop also accepts a finite timeout. Document linked startup and queued
  cancellation semantics.

- Require ArborRPC `~> 1.0.0-rc.1`.

- Start independent 1.x versioning for this newly extracted package.
- Preserve the published `2.0.0-rc.1` archive and tag; retire the superseded
  candidate after the replacement is published and its installation verified.
- Update installation, migration and release tooling for independent versions.

## 2.0.0-rc.1 — 2026-10-06

Published initial extraction candidate. Its 2.x version was a coordinated
versioning mistake; this new library now starts its independent 1.x line.
The existing release and tag remain available.

- Provide the independent `Arbor.ACP.*` client, native agent and generic adapter
  runtime. Vendor integrations move to the optional `arbor_acp_adapters` bundle.
- Use shared RPC ownership for child stdio, bounded writes and typed cleanup
  receipts. Retain legacy wire metadata and storage identifiers.
- Require the corrected RPC write handoff without changing ACP public APIs.
- Document [v1 to v2 migration](https://github.com/trust-arbor/arbor_mcp/blob/master/docs/guides/MIGRATING_V1_TO_V2.md).
- Consume ArborRPC from its separate repository through an explicit
  `ARBOR_RPC_PATH` during source development; published dependency metadata keeps
  the normal Hex version requirement.
- Add local-checkout installation, a credential-free echo quickstart, and the
  [ACP guide](docs/ACP_GUIDE.md) for client/agent APIs, handlers, configuration and
  troubleshooting. Include the guide and echo examples in source archives.
- Preserve host Logger policy on stdio startup and return known cleanup errors
  from transport close and client disconnect.
- Let adapters defer setter responses until the native agent acknowledges them,
  with explicit write-failure cleanup for pending correlations. Existing adapter
  return forms keep their response behavior.

Stable promotion remains gated on the unfinished 48-hour qualification.

## 2.0.0-dev

Initial package extraction from ExMCP. Full v2 runtime qualification remains pending.
