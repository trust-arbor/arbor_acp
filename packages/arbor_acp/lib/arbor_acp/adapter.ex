defmodule Arbor.ACP.Adapter do
  @moduledoc """
  Behaviour for adapting non-native CLI agents to ACP.

  Agents like Claude Code and Codex CLI have their own protocols (NDJSON streams,
  one-shot JSON output). Adapters translate between ACP JSON-RPC messages and the
  agent's native format.

  ## Required Callbacks

  - `init/1` — initialize adapter state
  - `command/1` — return the executable and args to launch the agent
  - `translate_outbound/2` — convert ACP message to native CLI format
  - `translate_inbound/2` — convert native CLI output line to ACP messages

  ## Optional Callbacks

  - `name/0` — short adapter identifier used in `_meta.ex_mcp` namespaces
  - `capabilities/0` — return static agent capabilities
  - `post_connect/1` — called after Port is opened
  - `handle_adapter_message/2` — handle process messages for adapter-managed subprocesses
  - `outbound_write_failed/3` — retire deferred response tracking after a failed native write
  - `shutdown/1` — clean up adapter-managed resources when the bridge closes
  - `env/1` — return child-process environment variables
  - `modes/0` — return supported operational modes for session responses
  - `config_options/0` — return supported config options for session responses
  - `list_sessions/2` — return available sessions (for `session/list`)
  - `fork_session/2` or `fork_session/3` — fork an existing session (for `session/fork`)
  - `auth_methods/1` — return initialize `authMethods` for adapter options
  - `auth_methods/2` — optionally return auth methods using adapter state
  """

  @type state :: term()

  @doc """
  Initialize adapter state from options.
  """
  @callback init(opts :: keyword()) :: {:ok, state()}

  @doc """
  Return the command and arguments to launch the agent subprocess.

  The bridge uses this to open a Port. For one-shot adapters that manage
  their own subprocess lifecycle, return `:one_shot` instead. For adapters
  that keep persistent subprocesses but need to own more than one Port, return
  `:adapter_managed` and implement `handle_adapter_message/2`.

  Return `{:error, reason}` when the options cannot be turned into a launch
  command; `Arbor.ACP.AdapterBridge` then stops with `reason`, so its
  `start_link/1` returns `{:error, reason}`.
  """
  @callback command(opts :: keyword()) ::
              {executable :: String.t(), args :: [String.t()]}
              | :one_shot
              | :adapter_managed
              | {:error, reason :: term()}

  @doc """
  Translate an outbound ACP JSON-RPC message to the native CLI format.

  Returns `{:ok, iodata, new_state}` to write data to stdin,
  or `{:ok, :skip, new_state}` when no output is needed (e.g., initialize
  is handled internally by the bridge), or `{:reply, result, new_state}`
  when the adapter can produce the JSON-RPC result directly, or
  `{:messages, messages, new_state}` when the adapter can emit ACP messages
  without writing to the native process, or
  `{:messages_and_reply, messages, result, new_state}` when the adapter can
  emit ACP messages before producing the JSON-RPC result directly, or
  `{:messages_and_write, messages, iodata, new_state}` when the adapter can
  emit ACP messages while also writing to the native process, or
  `{:reply_and_write, result, iodata, new_state}` when it can reply while
  also forwarding data to the agent process, or
  `{:pending_and_write, iodata, new_state}` to write a native request and emit
  its correlated ACP response later from `translate_inbound/2`. This explicit
  form suppresses the bridge's automatic setter/config success response; the
  adapter must settle the request once, including native errors, or leave it
  for the client's timeout/transport-close handling. The other return forms
  keep their automatic-response behavior, except `{:ok, :pending, state}`
  below. Adapters retaining a pending native
  correlation for this form must implement `outbound_write_failed/3`. Return
  `{:error, reason, new_state}` when the request can't be honored (e.g., a
  config value outside the adapter's enum). The bridge translates
  `{:error, _, _}` into a JSON-RPC error response back to the ACP client.
  Adapter-managed implementations may return `{:ok, :pending, state}` after
  writing to one of their own subprocesses when the ACP response will be
  emitted later from `handle_adapter_message/2`; the bridge never answers such
  a request itself, on any route.

  For `session/new`, `session/load` and `session/resume`, a form without a
  result (`{:ok, :pending, _}`, a write, `:messages`, `:messages_and_write`,
  `:pending_and_write`, `:one_shot`) leaves the response to the adapter, while
  `{:ok, :skip, _}` is answered with the bridge's synthesized session. When a
  write fails, the request is answered with the error and
  `outbound_write_failed/3` is called; responses among the messages (answers
  to other requests) are delivered anyway, notifications are not.
  """
  @callback translate_outbound(acp_message :: map(), state()) ::
              {:ok, iodata(), state()}
              | {:ok, :skip, state()}
              | {:ok, :pending, state()}
              | {:reply, result :: map(), state()}
              | {:messages, messages :: [map()], state()}
              | {:messages_and_reply, messages :: [map()], result :: map(), state()}
              | {:messages_and_write, messages :: [map()], iodata(), state()}
              | {:reply_and_write, result :: map(), iodata(), state()}
              | {:pending_and_write, iodata(), state()}
              | {:messages_and_reply_and_write, messages :: [map()], result :: map(), iodata(),
                 state()}
              | {:error, reason :: any(), state()}
              | {:one_shot, function(), state()}

  @doc """
  Translate one line of native CLI output to zero or more ACP messages.

  Returns:
  - `{:messages, [map()], new_state}` — one or more ACP JSON-RPC messages
  - `{:messages_and_write, [map()], iodata(), new_state}` — messages + data to write back to port
  - `{:skip_and_write, iodata(), new_state}` — no messages, but write data back to port
  - `{:partial, new_state}` — line accumulated, no complete messages yet
  - `{:skip, new_state}` — line ignored (non-JSON, irrelevant event, etc.)
  """
  @callback translate_inbound(raw_line :: String.t(), state()) ::
              {:messages, [map()], state()}
              | {:messages_and_write, [map()], iodata(), state()}
              | {:skip_and_write, iodata(), state()}
              | {:partial, state()}
              | {:skip, state()}

  @doc """
  Retire deferred response tracking when an outbound write fails.

  The bridge calls this optional callback whenever it cannot write what
  `translate_outbound/2` returned, in any form that writes, with the original
  ACP message, the write error, and the state returned by
  `translate_outbound/2`, before emitting the ACP error itself. Return state
  that no longer tracks the request (it is answered with that error) and
  ignores late replies for it. Do not emit a response or rewind native request
  IDs: a failed write may have reached the subprocess. This does not undo any
  native side effects. Responses the translation emitted for other requests
  are still delivered; its notifications are not.

  Required when `:pending_and_write` retains a pending correlation, or when
  any other form that writes leaves the request to be answered later.

  When the failed write was a client's response to an agent request, the agent
  is still waiting for it. Return `{:write, iodata, state}` to have the bridge
  write a small replacement in its place, such as an error answer on the same
  native id. If that write fails too, the native connection is broken and the
  bridge closes it. The client's `send_message/2` gets the original error.
  """
  @callback outbound_write_failed(acp_message :: map(), reason :: term(), state()) ::
              state() | {:write, iodata(), state()}

  @doc """
  Handle raw messages for adapter-managed subprocesses.

  The bridge calls this for messages it does not own, including shared owned
  subprocess frame and close notifications. The adapter is responsible for routing
  writes back to the correct subprocess and may return ACP messages to emit.

  Optional — only used by adapters whose `command/1` returns
  `:adapter_managed`.
  """
  @callback handle_adapter_message(message :: term(), state()) ::
              {:messages, [map()], state()}
              | {:partial, state()}
              | {:skip, state()}

  @doc """
  Identifies an owned subprocess frame's acknowledgement receipt.

  This optional pure callback returns `{shared_handle, frame_token}` for a
  matching frame, or `nil`. The bridge captures it before calling
  `handle_adapter_message/2`, then acknowledges only after translated output
  has been admitted to its bounded outbox. An overflow closes the adapter and
  does not grant more credit. The callback does not acknowledge or mutate state.
  """
  @callback subprocess_receipt(message :: term(), state()) ::
              {Arbor.RPC.Subprocess.t(), reference()} | nil

  @doc """
  Clean up adapter-managed resources before the bridge exits.

  Return the updated state, `{:ok, state}`, or `{:error, reason, state}` when
  child cleanup could not be confirmed. The bridge exposes a known cleanup
  failure to its closing caller. Existing callbacks returning plain state
  remain supported.

  Optional — defaults to no-op.
  """
  @callback shutdown(state()) :: state() | {:ok, state()} | {:error, term(), state()}

  @doc """
  Called after the Port is opened, before any ACP messages are processed.

  Return `{:ok, iodata, new_state}` to write initial data to the port
  (e.g., a JSON-RPC initialize handshake), or `{:ok, state}` to do nothing.

  Optional — defaults to no-op.
  """
  @callback post_connect(state()) :: {:ok, iodata(), state()} | {:ok, state()}

  @doc """
  Return environment variables for the child process.

  Values are merged with `adapter_opts[:env]`, with explicit adapter options
  taking precedence. Adapter subprocesses use an isolated environment by
  default: the bridge clears the parent environment, retains a small runtime
  baseline, and then applies these explicit values. Set
  `adapter_opts[:environment_policy]` to `:inherit` only when compatibility
  requires the subprocess to receive the full parent environment.

  Optional — defaults to an empty map.
  """
  @callback env(opts :: keyword()) :: map() | keyword()

  @doc """
  Return adapter-owned environment defaults, including variables to unset.

  Applied after the generic environment baseline and before `env/1` and the
  caller's explicit `:env`. Use `false` to unset a variable. This lets vendor
  packages own their session and credential policy without changing the
  public `env/1` result. Optional — defaults to an empty map.
  """
  @callback environment_defaults(opts :: keyword()) :: map() | list()

  @doc """
  Return static agent capabilities for the initialize response.

  Optional — defaults to an empty map.
  """
  @callback capabilities() :: map()

  @doc """
  Return the operational modes this agent supports.

  Each mode is a map with `"id"`, `"name"`, and optional `"description"`.
  Returned in session setup responses under `"modes"`.

  Optional — defaults to an empty list.
  """
  @callback modes() :: [map()]

  @doc """
  Return the config options this agent supports.

  Each option should follow the stable ACP select shape with `"id"`, `"name"`,
  `"type"`, `"currentValue"`, `"options"`, and optional `"category"` and
  `"description"`. Returned in session setup and config responses under
  `"configOptions"`.

  Optional — defaults to an empty list.
  """
  @callback config_options() :: [map()]

  @doc """
  Return authentication methods advertised in the initialize response.

  Optional — defaults to an empty list.
  """
  @callback auth_methods(opts :: keyword()) :: [map()]
  @callback auth_methods(opts :: keyword(), state()) :: [map()]

  @doc """
  List available sessions for this agent.

  Returns `{:ok, sessions, new_state}` where sessions is a list of maps
  with `"sessionId"`, `"cwd"`, and optional `"title"`, `"updatedAt"`.
  `params` is the decoded `session/list` params map, including optional
  `"cwd"` and `"cursor"` values.

  Optional — adapters that implement it are automatically advertised as
  supporting `session/list`.
  """
  @callback list_sessions(params :: map(), state()) ::
              {:ok, [map()], state()} | {:error, any(), state()}

  @doc """
  Fork an existing session.

  Optional — adapters that implement it are automatically advertised as
  supporting `session/fork`.
  """
  @callback fork_session(params :: map(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()}

  @doc """
  Fork an existing session, with the option of answering later.

  Optional. When an adapter exports it, `AdapterBridge` calls it instead of
  `fork_session/2` and passes the JSON-RPC id of the `session/fork` request.
  Besides the `fork_session/2` results it may return `{:pending, state}`: the
  bridge then sends nothing, and the adapter answers `request_id` itself with
  a response or error message from `handle_adapter_message/2`. Use it when the
  fork is only known to have worked after the native agent confirms it.
  """
  @callback fork_session(params :: map(), request_id :: term(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()} | {:pending, state()}

  @doc """
  Short identifier for the adapter, such as `"claude_sdk"` or `"codex"`.

  `AdapterBridge` reports it as `_meta.ex_mcp.native.adapter` on every ACP
  message derived from a native line, and adapters use it as the key for their
  own extension data under `_meta.ex_mcp`. When not implemented, the bridge
  derives it from the module's last name segment in lower case.
  """
  @callback name() :: String.t()

  @optional_callbacks [
    environment_defaults: 1,
    name: 0,
    capabilities: 0,
    post_connect: 1,
    env: 1,
    modes: 0,
    config_options: 0,
    auth_methods: 1,
    auth_methods: 2,
    list_sessions: 2,
    fork_session: 2,
    fork_session: 3,
    handle_adapter_message: 2,
    outbound_write_failed: 3,
    subprocess_receipt: 2,
    shutdown: 1
  ]
end
