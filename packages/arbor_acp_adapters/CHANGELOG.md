# Changelog

## Unreleased

## 1.0.0-rc.8 — 2026-12-14

- Codex inherits resolved sandbox and approval policies on ordinary turns. Workspace modes respect configured roots, network access and temporary directory exclusions. Session directories are runtime roots. History preserves structured images, command inputs and verified direct child messages with optional effort. Native CI now uses Codex 0.178.0.
- Claude uses the applied model on fresh starts, escapes Markdown fences in displayed tool errors, and supports a host-authorized `:write_preview` reader for Write approvals. It normalizes CRLF in the previous text.

- Codex now preserves saved model and reasoning settings when reopening on the same provider. Loading or resuming an idle saved session refreshes client MCP tools, including when the client clears its servers. The adapter rejects unsafe refreshes. Hosts that authorize client servers opt into the experimental background-terminal check by default. See [reopening an ACP session](docs/CODEX_NATIVE_API.md#reopening-an-acp-session).

- Require ArborACP `~> 1.0.0-rc.8` for consistent prompt cancellation. The compatibility checks track claude-agent-acp `b150a6c`, codex-acp `75dccc1`, pi-acp `47dacdf` and ZCode `82a618d`. These revisions identify the upstream comparison points. The live checks below used the versions listed there.

- Fix: Claude: a prompt cancelled with `session/cancel` is answered with the `cancelled` stop reason, which ACP v1 now requires, and keeps the usage and `_meta` of Claude Code's result for the interrupted turn. Claude Code reports an interrupt as an ordinary result, so the prompt was answered `refusal`, or `end_turn` after a tool round. A prompt held for its background subagents could also wait after the cancel for a result that never came.
- Fix: Claude: a turn that Claude Code starts on its own (when a background task finishes, or for a peer, coordinator or observer message) no longer answers the client's waiting prompt. Before, the client got that turn's stop reason, text and usage as its prompt's answer, and the prompt's real reply streamed after it. The turn's updates still stream, it ends with a `session_info_update` whose status is `autonomous_turn_ended`, and the prompt is answered by its own result. Each user message the adapter writes now carries a `uuid` for this. A Claude Code that does not report `origin` on results answers the prompt as before.
- Claude: `session/cancel` now withdraws the cancelled prompt from Claude Code's queue, as claude-agent-acp's v1 cancel does: it writes a `cancel_async_message` for that prompt's `uuid`, then a plain `interrupt`. A prompt still waiting behind a turn that Claude Code started on its own is answered `cancelled` without being run once Claude Code confirms that it withdrew it, and the next queued prompt starts. Only that prompt is withdrawn: background-task notifications waiting in Claude Code's queue survive a cancel, and Claude Code still runs them. The interrupt still stops the turn that is running, including one Claude Code started on its own. A Claude Code without `cancel_async_message` rejects the request and still runs such a prompt, which is then answered `cancelled` by its own result.
- Fix: Pi: a prompt that an extension command or `input` handler consumed without a model run (Pi 1.x `disposition: "handled"`) was never answered, and every later prompt on the session queued behind it, even after `session/cancel`. It is now answered `end_turn` and the next queued prompt starts, once the reply to a `get_state` sent after the `handled` reply shows that no model run started meanwhile, as pi-acp checks: an extension command can start a run it does not wait for. Pi before 1.x sends no disposition, so there it still hangs.
- Fix: Pi: a turn that failed at the provider (a 401, 429 or 5xx, automatic retries that gave up, or a failed automatic compaction) was answered as a successful, empty `end_turn`. It is now a JSON-RPC error with the provider's message, such as `429: rate limited` or `overloaded (after 3 retries)`, with the provider's text cut at 4,000 characters. A rejected or missing credential is `-32000` (auth required) with the auth methods; anything else is `-32603`. The next queued prompt still starts. "Retry finished, resuming." is shown only when a retry succeeded, and "Compaction finished, resuming." only when the compaction did.
- Fix: Pi: a 403, quota, permission or "not configured" error from a refused prompt was reported as auth required with a fixed login hint. Only a rejected or missing credential is auth required now, and the provider's message is kept.
- Fix: Pi: a `session/prompt`, `session/set_mode`, `session/set_model` or `session/set_config_option` naming a session other than the adapter's current one (for example the first of two `session/new` calls) ran in the current session's Pi process and switched the adapter to the wrong session id. It now fails with "Session … is not loaded; send session/load or session/resume first" and nothing reaches Pi: `-32602` for prompts and config options, `-32603` for mode and model, as the bridge maps those.
- Reviewed the reference adapters through claude-agent-acp `c94ba9e` (0.115.1, Claude Code 2.1.337), codex-acp `f2d3d65` (2.13.0 and later, Codex 0.174.0), pi-acp `c3ffead` (0.0.35) and ZCode `82a618d` (4.2.0). ZCode 4.2.0 arrived as one 1,315-file source sync, so its review covered the protocol surface the adapter uses (method table, schemas, dispatch, event mapper, stdio framing and `app-server` launch, all unchanged) rather than the whole commit. The credential-free lifecycle tests pass against Claude Code 2.1.340, Codex 0.174.0, Pi 1.6.0 and ZCode 4.2.0. Prompts and cancels were run live only against Claude Code 2.1.340: a running prompt, a prompt waiting behind a turn Claude Code started on its own, and a background-task notification that arrived during a cancelled prompt and still ran. Known gaps from the review that are not fixed yet include: Codex ignores managed approval requirements when offering modes and never sets bounded gateway retries; ZCode keeps text that its 4.2 repetition guard discards; Pi does not map `length` to `max_tokens` and shows compaction progress only for event names Pi no longer sends; Claude reports a mode change before Claude Code accepts it.

## 1.0.0-rc.7 — 2026-12-03

- Require ArborACP 1.0.0-rc.7, whose client serves MCP-over-ACP requests sent during session setup. No adapter changes.

## 1.0.0-rc.6 — 2026-11-29

- Require ArborACP 1.0.0-rc.6, whose bridge calls `fork_session/3`, so a Claude `session/fork` is answered only once Claude Code has confirmed the start. Require ArborRPC 1.0.0-rc.5 for its fix to large writes closing the child.

- **Security:** Claude: a managed session no longer starts when Claude Code skipped an invalid settings file. The adapter asks Claude Code for its settings report at every start, and if a file was skipped, `session/new`, `session/load` or `session/resume` fails with an error that names the file and carries the entries in `data.settingsErrors`. Before, the session ran without that file's permission rules, sandbox settings and hooks, and nothing told the client. A Claude Code version without the report starts as before.
- Fix: Claude: `session/new`, `session/load`, `session/resume` and `session/fork` on a managed session are answered once Claude Code has confirmed the start, not as soon as the process is spawned. If Claude Code refuses to start or exits first, for example under a managed policy that disallows the configured MCP servers, the request fails with Claude Code's own message. Before, it succeeded and the next `session/prompt` failed with "Unknown Claude session". A start that is neither confirmed nor refused fails after `:start_timeout` milliseconds (default 60,000). These requests now take as long as Claude Code takes to start (under a second in local testing), and session updates are held until the reply has been sent. A `session/load` or `session/resume` refused over settings keeps the stored history. A `session/fork` that fails to start removes the copy it made, since the client never received its id. Holding the `session/fork` reply needs an `arbor_acp` whose bridge calls `fork_session/3`; with an older one the fork is answered at once as before, and a fork that then fails to start is closed. Sessions started with `managed: false` are unchanged.
- Fix: ZCode: a `session/send` that ZCode rejects no longer leaves the prompt marked active. ZCode 4 refuses an unavailable model on the send itself and sends no turn event afterwards, so every later `session/prompt` on that session was queued and never started. The rejected prompt now gets its error, and the next queued prompt starts.
- Fix: Claude: a tool call whose input has a field of the wrong type (for example `Read` with a numeric `file_path`, or `MultiEdit` whose `edits` is not a list) no longer crashes the adapter. The unusable field is treated as absent and the raw input is still reported.
- Fix: Claude: hook liveness heartbeats (Claude Code 2.1.323+) are no longer reported as `tool_call_update` for a tool call that was never announced.
- Fix: Codex: a thread that reports the `priority` service tier, which is how Codex 0.166+ reports a configured `fast` tier, shows Fast mode as on.
- Reviewed the reference adapters through claude-agent-acp `e28b50d` (0.113.0, Claude Code 2.1.331), codex-acp `68096e5` (2.12.1, Codex 0.172.0), pi-acp `41fb17a` (0.0.35) and ZCode `a4b4445` (4.0.0). Known limitation: on Codex 0.166 and later, a custom model provider (gateway authentication, `MODEL_PROVIDER`, or `model_provider` in `CODEX_CONFIG`) can fail the first prompt with `modelProviderMismatch`, because the provider is set per thread and not when the app-server starts. The default OpenAI and ChatGPT flows are not affected.

## 1.0.0-rc.5 — 2026-10-31

- Require the coordinated ArborRPC 1.0.0-rc.4 candidate. Require ArborACP 1.0.0-rc.5 for the current core API.

- Codex `session/prompt` requires a caller-supplied `cwd` to resolve inside the session's bound workspace or an `additionalDirectory` stored as its creation-time real path. Each stored directory is re-checked with `authorize_workspace` on every prompt and dropped if it no longer resolves to that path or is no longer authorized. `thread/start` `writableRoots` uses that filtered list. `thread/started` cannot widen or replace those approved directories. The resolved real path is forwarded to `turn/start`. A path outside those roots or that cannot be resolved is rejected without sending `turn/start`. An omitted `cwd` is unchanged.

- Claude uses one private home per connection, shared by its separate session processes. Closing a generated-home session removes its history; disconnect removes the home. Caller-owned homes retain history on close. Reauthentication restarts idle managed children to refresh native credentials, retaining conversation ids and preferences.
- Codex load/resume requires the bound canonical workspace, including when sibling directories share an allowed root. Claude custom-id aliases are bounded to 1,024 recently closed entries / 1 MiB per connection; native UUIDs remain the durable identifier with persistent homes.
- Preserve generated Pi homes and report cleanup failures; shutdown retries failed child-home and login-home cleanup after repair.

- Isolate implicit Anthropic profiles alongside generated Claude homes. Terminal login uses the initialized home, and macOS cleanup removes only its scoped Keychain services. Failed credential cleanup retains generated state and returns an error for retry; caller-owned homes are preserved.

- Codex keeps one private home per app-server connection. Closing threads preserves it; ending the connection removes generated state.

- Keep terminal login in a private connection home and seed only its credential files into generated Pi child homes. Retire Pi homes after unexpected exits and roll back failed Claude fork launches. Caller-owned homes are never seeded or removed.

- Track generated vendor homes by owner and directory identity, preserving caller-provided homes even when their names use the generated prefix. Managed Claude sessions launch, list, load and fork through their connection home; managed Pi removes its home after child cleanup and allocates a fresh home on restart.

- Fix: Codex completions settle only the active turn, and a late start reply cannot reactivate a prompt that has finished.

- **Security:** Pi `session/delete` (and auth-failure cleanup) now deletes through `WorkspacePath.rm_within/2`, which canonicalizes once, fails closed on an unfinished symlink walk, and unlinks by walking from the filesystem root through the resolved root with `cd -P` and an inode check at each ancestor so a file or ancestor swapped for an outside symlink after the check is not followed.
- **Security:** Claude SDK: each ACP session on a connection now owns its own Claude Code process, so sessions no longer share SDK conversation state. `command/1` returns `:adapter_managed` by default (this is a default and API change). Pass `managed: false` to keep the previous single-process translation path; unit and golden tests use that escape hatch so they still exercise the protocol mapper rather than spawn a process per session.
- **Security:** Claude SDK: `session/load`, `session/resume`, `session/list`, `session/new`, `session/fork` and `session/delete` reject a `cwd` outside the session's `:workspace_roots`. The implicit default root is the adapter `cwd` captured at `init/1`, not the current session's working directory, so an authorized sibling folder is not rejected after the first session moves. Paths are canonicalized with `WorkspacePath` before both authorization and SessionStore, so a lexical `cwd=/outside/link/..` cannot list or delete an outside transcript. Session-store calls disable Git worktree discovery so a worktree outside the roots cannot be listed or deleted.
- **Security:** Claude SDK: `authorize_workspace` is fail-closed. Only `:ok`, `true`, and `{:ok, _}` count as allow; `{:error, :denied}`, `:error`, and any other result are denied.
- **Security:** Claude SDK: `session/prompt`, `session/set_mode`, `session/set_config_option` and `session/cancel` reject an unknown or closed `sessionId` instead of falling through to the current session's process. `session/fork` starts a new Claude process, resumes the copied transcript (`--resume` of the forked id), and inherits the parent session's permission policy rather than the current session's. `init(resume: uuid)` is not copied onto independent `session/new` children. Client responses (permission, file, elicitation) are routed to the session that issued the request. A session that set `allowDangerouslySkipPermissions: false` keeps that constraint on the child argv.
- **Security:** Codex: `session/load` and `session/resume` require a thread this connection already bound. The binding is recorded when `session/new` materializes a thread id (and on a later authorized load or resume of that id) and is kept after `session/close`. Unknown persisted ids are denied. A custom `authorize_workspace` callback cannot move a bound or closed thread to another workspace.
- **Security / behaviour change:** Claude, Codex and Pi no longer load workspace agent config by default. Claude is launched with `--setting-sources user` and `--strict-mcp-config`, so a repo `.claude/settings*.json` hook or `.mcp.json` server is ignored and only host-supplied `:mcp_servers` / `:mcp_config_path` are used. Each adapter also mints a private 0700 config dir (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `PI_CODING_AGENT_DIR`) unless `:claude_config_dir`, `:codex_home` or `:agent_dir` is set, or the same path is supplied in `:env`. Claude and Codex homes are scoped to the connection; Pi allocates a separate home per child launch. Stores and terminal login use the effective configured home, and generated directories are removed after their owning processes stop. Codex's minted home has no `AGENTS.md`, writes `project_doc_max_bytes = 0` and `[features] skills = false`, and does not mark the project trusted, so Codex 0.165 does not read workspace `AGENTS.md`, `.codex/config.toml`, or `.agents/skills`. Pi is launched with `--no-context-files` and `--no-approve`, does not advertise workspace `AGENTS.md`, ignores inherited `PI_CODING_AGENT_DIR` and Pi trust metadata, and refuses a `pi` executable that resolves inside the workspace unless the host set `:cli_path` or `:pi_command`. Pi no longer merges `{cwd}/.pi/settings.json` or loads project prompts/skills/extensions. **Disruption:** existing vendor logins, global settings, models, skills and prompts under `~/.claude`, `~/.codex` and `~/.pi` are invisible to the child, which starts from an empty minted home. Adapter cleanup deletes that generated home, including any transcripts and credentials written there during the session. **To keep today's behavior:** pass `trust_workspace_config: true` (workspace files and the normal vendor home; `piCommand` from a project file stays ignored) or set `:claude_config_dir`, `:codex_home` or `:agent_dir` to the directories you already use.
- Pi: every Pi request that reads or changes the session now runs as one serialized operation: a session setup (`new_session`/`switch_session`, then its queries), a switch back to the previous session, a model switch (`set_model`, then its refresh) and the `get_session_stats` usage request. The next one is sent only after the previous one has its reply or failed. Pi does not await one input line before the next and finishes session changes and `set_model` asynchronously, so overlapping requests could complete in either order: setup replies could describe the previous session, overlapping setups could report each other's session, and a model switch could land on the wrong session. A queued model switch or usage request is sent only while its session is still the adapter's session. `session/set_model` still answers at once with the optimistic configuration; a waiting switch is replaced by a newer one for the same session.
- Pi: `set_model` is a correlated request, and the adapter refreshes the session's model and thinking levels only after Pi answers it, so the refresh describes the new model and a rejected switch reports the model Pi kept. The adapter follows Pi's `thinking_level_changed` events, and a `set_mode` sent while a refresh is outstanding keeps its level.
- Pi: a session change that Pi rejects, or that a Pi extension cancels (`cancelled: true`), fails the ACP request instead of reporting the requested session, and the adapter keeps serving the previous session, which the client still uses. Unmanaged, the adapter's workspace and settings go back, and Pi is switched back to the previous session's file if the change had already succeeded. Managed, where the setup already replaced the Pi process (a load starts it with `--session <requested file>`), a new process resumes the previous session's file. Model switches waiting behind the setup then go to the previous session.
- Pi: when the ACP request of a running setup ends (the client's request timeout, a `$/cancel_request`, or the caller going away), it fails with `-32800` at once. The adapter assumes no outcome Pi has not reported. Unmanaged, a change Pi has not answered stays in flight; new setups fail at once with "Pi has not answered an earlier session change" rather than wait, and Pi's late answer decides (a late success sends Pi back to the previous session). Managed, the previous session's process is restored at once. If Pi never answers, queued model switches are never sent; their ACP requests were already answered.
- Pi: a prompt never overlaps a session change, so its updates are tagged with the session Pi ran it in. A `session/prompt` (including a slash command) sent while a `session/new`, `session/load` or `session/resume` is waiting or running, or while Pi is switched back after a setup, fails at once with "Pi is changing sessions; send the prompt again once the session change completes". A setup first answers the running prompt, queued prompts and running prompt commands as cancelled, and asks Pi to abort; previously a managed setup dropped them unanswered with the old process.
- Pi: **behaviour change:** `session/close` and `session/delete` of the active session, managed or unmanaged, answer its running prompt, queued prompts and running prompt commands with `stopReason: "cancelled"` instead of dropping them unanswered; an unmanaged Pi is also asked to abort.
- Pi: a managed `session/close` or `session/delete` that ends the Pi process while a setup is running answers that setup's ACP request with an error instead of leaving it to time out; a setup waiting behind it starts next.
- Pi: if Pi cannot switch back to the previous session, the adapter no longer claims that session: prompts and session settings fail with an error until a new setup succeeds.
- Pi: an untracked reply, such as a setup query answered after its setup ended, never changes the session state; an untracked `get_state` reply no longer repoints the session id, session file or thinking level.
- Pi: a `session/new`, `session/load` or `session/resume` that cancels a running prompt no longer crashes the AdapterBridge. It needs the ArborACP AdapterBridge that accepts `:messages` and `:messages_and_write` for session setups (see the core changelog).
- Pi: **behaviour change:** an unmanaged setup waiting behind another operation returns `{:ok, :pending, state}`, like a managed one, instead of `{:ok, :skip, state}`. The bridge answered `:skip` at once with a session id it made up, and the setup was then answered a second time when it ran.
- Pi: after a setup or close answers a running prompt as cancelled, the next prompt waits until Pi settles the aborted turn, and the aborted turn's streamed output, `agent_end` and `agent_settled` answer nothing. Previously, when a Pi extension refused the session change, the old turn's events answered the next prompt with the old turn's text.
- Pi: a setup or close asks Pi to abort only when a prompt is running; prompt commands such as `/session` are answered as cancelled without an `abort`.
- Pi: a slash command whose write to Pi fails, whether a built-in command or a slash prompt forwarded to Pi, is no longer left pending, so a later close or setup cannot answer it a second time.
- Pi: a prompt that Pi refuses starts the next queued prompt at once. Previously the queue waited for an `agent_settled` that never comes.
- Pi: a managed `session/cancel` answers the queued prompts even when the `abort` write fails.
- Pi: implement `outbound_write_failed/3`. When the consumer cannot write a prompt, prompt command, setup or model switch, the adapter stops tracking it (Pi never received it), so it is not answered again.
- Claude SDK, Codex, ZCode and Pi: when a client's answer to an agent request cannot be written, for example an oversized file read, user-input or dialog answer, the agent gets a small replacement on the same id instead: a control error (Claude), a JSON-RPC error (Codex), a denial (ZCode) or a cancel (Pi). Previously the agent waited for the dropped answer with no timeout, the prompt stayed pending, and later prompts queued behind it. A managed Pi writes the cancel itself; when that write fails too, Pi is closed and its exit answers what it had pending, and the client still gets the write error.
- Pi: a managed Pi that cannot be written to while Pi opens a notification or an empty dialog is treated as exited; its auto-cancel returned an error from `translate_inbound/2`, which the managed path did not handle.
- Claude SDK and Pi: `outbound_write_failed/3` retires only what the failed translation itself started, never a request matched by the failed message's id. A client's response to a Claude file read or a Pi extension request can share its id with a prompt already running, and a failed write of that response cleared the prompt, so the next prompt started at once and the old turn's result answered it.
- Claude SDK: implement `outbound_write_failed/3`. A prompt or control request whose write the bridge rejected (for example an oversized prompt while the port stays open) is no longer pending, so the next prompt starts instead of queueing behind a turn Claude never received, a later `result` answers nothing, and a held Auto fallback notice goes out with the next request.
- Codex and ZCode: `outbound_write_failed/3` retires every native request the failed write was to send, not only native-API requests (Codex) or setters (ZCode), and clears a prompt it made active. A late native reply can no longer answer a `session/new`, `session/load`, `session/resume`, `session/list`, `session/fork`, `session/prompt` or `authenticate` request that the bridge already answered with the write error, and the next ZCode prompt is no longer queued behind one ZCode never received.
- Pi: `session/close` and `session/delete` of the current session make the adapter forget it, so an operation still in flight, such as a model-switch refresh, publishes nothing for the closed session.
- Pi: `session/delete` of another session that the session map does not know no longer falls back to deleting the current session's file.
- Claude SDK: render Write tool calls that use Claude Code's `path`, `file_text` or `file_content` input aliases as file diffs.
- Claude SDK: report Claude Agent SDK 0.3.310 (was 0.3.238) in the `CLAUDE_AGENT_SDK_VERSION` environment variable the adapter passes to Claude Code, matching the SDK that claude-agent-acp 782e463 ships.
- Codex: `session/load` and `session/resume` of a thread that this connection started and has not closed now succeed before the thread's first prompt. Codex has no rollout for it yet, so the adapter reads the live thread with `thread/read`, and the session keeps the load's authorized `cwd` and requested model. Any other thread, including one closed with `session/close`, still gets Codex's "no rollout found" error: `thread/read` does not subscribe, and attaching an unsubscribed thread would leave its prompts without `turn/completed`.
- Pi: discover the selected model's thinking levels during session setup and after model switches, publish context-window usage from session stats, and forward live session rename events to ACP clients as title updates (a cleared name clears the title). Model-specific levels need Pi 0.81.0 or newer. Pi 0.80.x, which lacks `get_available_thinking_levels`, still works: sessions start normally and offer the static levels.

## 1.0.0-rc.4 — 2026-10-26

- Require `arbor_rpc` 1.0.0-rc.3. Its `Subprocess.close/1` closes a child's stdin and waits `:eof_grace` before signalling it, and its C compiler is optional.
- Docs: ArborRPC releases after `1.0.0-rc.2` install without a C compiler, and adapter starts then fail with `:native_helper_unavailable`. The README and usage rules now say so and recommend `config :arbor_rpc, native_helper: :required`.

## 1.0.0-rc.3 — 2026-10-22

- **Security:** a project's `.pi/settings.json` can no longer choose the executable the Pi adapter spawns. `piCommand` is honored from adapter options (`:cli_path`/`:pi_command`), `PI_ACP_PI_COMMAND`, or the global agent settings only; the project value is ignored. Previously an untrusted repository could run an arbitrary program at `session/new`.
- **Security:** the Pi edit-snapshot workspace root is the host-supplied session `cwd`; the `cwd` the agent reports in `get_state` no longer replaces it, so an agent cannot widen the rc.2 snapshot containment.
- **Security:** Codex and ZCode `:workspace_roots` checks use the shared `WorkspacePath` canonicalizer, which now resolves symlinks before `..` (see the core changelog); `<root>/link/../…` escapes are rejected.
- Fix: ZCode `session/list` returns `{:error, reason, state}` for a relative or unauthorized `cwd` instead of a bare `{:error, reason}`, which crashed the AdapterBridge (#7).

## 1.0.0-rc.2 — 2026-10-22

- **Security:** Pi edit snapshots are taken only for regular files of at most 1 MiB inside the session workspace. An agent-named path (absolute, `..` or a symlink escape) could previously send any readable file's contents to the ACP client as a diff (#5).
- **Security:** reject Claude Code and Pi CLI option values that would be parsed as extra flags, the argument injection behind CVE-2026-96620 (a value such as `--mcp-config …` could start an arbitrary command). `ClaudeSDK.Protocol.command/1` and `Pi.cli_command/1` now return `{:error, {:invalid_option, key, reason}}` for a value starting with `-` or one that is not a string, checked in the exact form it would reach argv. Claude `--resume` and `--session-id` values must be session UUIDs.
- Add pinned real-Codex native CI and opt-in authenticated release qualification with sanitized receipts and verified subprocess cleanup.
- Cancel native callbacks scoped to a completed turn when Codex omits a separate request-resolution event, preserving unrelated requests and suppressing late replies.
- Add the Codex native API: arbitrary methods, complete native events and server-request replies, explicit exclusive/shared ownership modes and managed native parameter overrides. Stop the native handshake when initialization fails.
- Refresh published-RC installation guidance and consolidate current documentation.


## 1.0.0-rc.1 — 2026-10-08

- Document core Client's explicit `prompt_text/4` collection contract and
  truncation reporting for adapted connections.

- Use the core Client entrypoint consistently in adapter launch examples;
  session and prompt APIs remain in ArborACP.
- Ship agent usage rules in Hex archives and ExDoc, with downstream UsageRules
  setup guidance and API-reference validation through the existing docs gate.
- Update lifecycle examples and tests for core ACP tagged status and bounded stop.

- Require ArborRPC `~> 1.0.0-rc.1` and ArborACP `~> 1.0.0-rc.1`.

- Start independent 1.x versioning for this newly extracted package.
- Preserve the published `2.0.0-rc.1` archive and tag; retire the superseded
  candidate after the replacement is published and its installation verified.
- Update installation, migration and release tooling for independent versions.

## 2.0.0-rc.1 — 2026-10-06

Published initial extraction candidate. Its 2.x version was a coordinated
versioning mistake; this new library now starts its independent 1.x line.
The existing release and tag remain available.

- Extract Claude Code, Codex, Pi and ZCode adapters into an optional vendor bundle
  under `Arbor.ACP.Adapters.*`; native ACP core consumers do not need this package.
- Use the generic ACP bridge and shared RPC subprocess handles for managed
  sessions and finite utilities, with explicit ACK, bounded credit and typed
  cleanup. Vendor CLI executables remain separate prerequisites.
- Retain legacy `_meta.ex_mcp` extensions and Pi session storage identifiers.
- Document [v1 to v2 migration](https://github.com/trust-arbor/arbor_mcp/blob/master/docs/guides/MIGRATING_V1_TO_V2.md).
- Consume the separate ArborRPC checkout through `ARBOR_RPC_PATH`; use
  `ARBOR_V2_LOCAL=1` only for the sibling ACP core during source development.
- Add complete installation/session examples and a packaged
  [adapter guide](docs/ADAPTER_GUIDE.md) covering CLI prerequisites, environment,
  authentication, workspace/MCP policy and vendor differences.
- Honor Claude `read_file.max_bytes` on correlated UTF-8 responses. Invalid
  limits and oversized or malformed contents return control errors without
  truncation; ACP line limits and independent bridge bounds remain unchanged.
- Read ZCode model and reasoning choices from current session snapshots while
  preserving legacy catalogs and session isolation. Model, mode and reasoning
  setters now report native rejection instead of acknowledging success before
  the CLI responds; partial settings updates retain the full model catalog.
- Send explicit ZCode prompt model overrides through the current `modelSelection`
  field, preserving supported reasoning choices and validating them before
  sending or queuing. Prompts without overrides use the native session selection.

Stable promotion remains gated on the unfinished 48-hour qualification; captured
vendor fixtures do not certify live vendor/network behavior.

## 2.0.0-dev

Initial package extraction from ExMCP. Full v2 runtime qualification remains pending.
