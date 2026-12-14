defmodule Arbor.ACP.Adapters.ClaudeSDK.Protocol do
  @moduledoc false

  # Pure helpers for Claude Code's SDK-flavoured stream-json protocol.
  #
  # The official `@anthropic-ai/claude-agent-sdk` still launches Claude Code, but
  # it uses a richer stdin/stdout protocol than the basic CLI stream. This module
  # keeps that wire-shape construction side-effect free.

  alias Arbor.ACP.Adapters.ClaudeSDK.SessionStore
  alias Arbor.ACP.Adapters.Internal.Maps, as: MapHelpers
  alias Arbor.ACP.Adapters.Internal.RuntimeHome

  @sdk_version "0.3.310"

  @permission_modes %{
    default: "default",
    accept_edits: "acceptEdits",
    plan: "plan",
    auto: "auto",
    dont_ask: "dontAsk",
    bypass_permissions: "bypassPermissions",
    bypass: "bypassPermissions"
  }

  @doc "Builds the Claude Code command line used by SDK-style sessions."
  @spec command(keyword()) ::
          {String.t(), [String.t()]} | {:error, {:invalid_option, atom(), String.t()}}
  def command(opts) do
    with :ok <- validate_command_argv(opts) do
      args =
        [
          "--output-format",
          "stream-json",
          "--verbose",
          "--input-format",
          "stream-json"
        ]
        |> append_thinking(opts)
        |> append_optional(opts, :effort, "--effort")
        |> append_optional(opts, :max_turns, "--max-turns")
        |> append_optional(opts, :max_budget_usd, "--max-budget-usd")
        |> append_optional(opts, :model, "--model")
        |> append_optional(opts, :fallback_model, "--fallback-model")
        |> append_optional(opts, :agent, "--agent")
        |> append_permission_prompt(opts)
        |> append_tools(opts)
        |> append_mcp_config(opts)
        |> append_permission_mode(opts)
        |> append_flag(
          opts,
          :allow_dangerously_skip_permissions,
          "--allow-dangerously-skip-permissions"
        )
        |> append_flag(opts, :include_partial_messages, "--include-partial-messages", true)
        |> append_setting_sources(opts)
        |> append_flag(
          opts,
          :strict_mcp_config,
          "--strict-mcp-config",
          not RuntimeHome.trust_workspace_config?(opts)
        )
        |> append_repeated(opts, :additional_directories, "--add-dir")
        |> append_optional(opts, :resume, "--resume")
        |> append_optional(opts, :resume_session_at, "--resume-session-at")
        |> append_flag(opts, :fork_session, "--fork-session")
        |> append_optional(opts, :session_id, "--session-id")
        |> append_extra_args(opts)

      {cli_path(opts), args}
    end
  end

  @doc "Returns the Claude Code executable path used for SDK-style sessions."
  @spec cli_path(keyword()) :: String.t()
  def cli_path(opts) do
    Keyword.get(opts, :cli_path) || System.get_env("CLAUDE_CODE_EXECUTABLE") || "claude"
  end

  @doc "Environment required for Claude Code's SDK entrypoint."
  @spec env(keyword()) :: map()
  def env(opts) do
    RuntimeHome.put(
      %{
        "CLAUDE_CODE_ENTRYPOINT" => "sdk-ts",
        "CLAUDE_AGENT_SDK_VERSION" => @sdk_version
      },
      opts,
      :claude
    )
  end

  @doc "Encodes one SDK message as an NDJSON line."
  @spec line(map()) :: String.t()
  def line(message), do: Jason.encode!(message) <> "\n"

  @doc "Builds a host-to-Claude SDK control request."
  @spec control_request(String.t(), map()) :: map()
  def control_request(request_id, request) do
    %{"type" => "control_request", "request_id" => request_id, "request" => request}
  end

  @doc "Builds a success response for a Claude-originated control request."
  @spec control_success(String.t(), map() | nil) :: map()
  def control_success(request_id, response \\ %{}) do
    %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "success",
        "request_id" => request_id,
        "response" => response || %{}
      }
    }
  end

  @doc "Builds an error response for a Claude-originated control request."
  @spec control_error(String.t(), String.t()) :: map()
  def control_error(request_id, error) do
    %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "error",
        "request_id" => request_id,
        "error" => error
      }
    }
  end

  @doc "Builds the initial SDK control request sent after process startup."
  @spec initialize_request(keyword(), String.t()) :: map()
  def initialize_request(opts, request_id) do
    request =
      %{"subtype" => "initialize"}
      |> maybe_put("appendSystemPrompt", Keyword.get(opts, :append_system_prompt))
      |> maybe_put("systemPrompt", system_prompt(Keyword.get(opts, :system_prompt)))
      |> maybe_put("planModeInstructions", Keyword.get(opts, :plan_mode_instructions))
      |> maybe_put("title", Keyword.get(opts, :title))
      |> maybe_put("skills", Keyword.get(opts, :skills))
      |> maybe_put("agents", Keyword.get(opts, :agents))
      |> maybe_put("promptSuggestions", Keyword.get(opts, :prompt_suggestions))
      |> maybe_put("agentProgressSummaries", Keyword.get(opts, :agent_progress_summaries))
      |> maybe_put("forwardSubagentText", Keyword.get(opts, :forward_subagent_text))

    control_request(request_id, request)
  end

  @doc """
  Builds a user message for a prompt turn.

  The message carries a fresh `uuid`, as the SDK's `SDKUserMessage` does.
  Claude Code names it in the `user_message_uuids` (older CLIs:
  `user_message_uuid`) of the result that answers the prompt, and in the
  `still_queued` list of an `interrupt` response, so the adapter can tell
  its own prompt's result from one of a turn Claude Code started on its
  own. A cancel withdraws the prompt from Claude Code's queue by it
  (`cancel_async_message`).
  """
  @spec user_message(String.t() | nil, list() | String.t()) :: {:ok, map()} | {:error, String.t()}
  def user_message(session_id, prompt) do
    with {:ok, content} <- prompt_content(prompt) do
      {:ok,
       %{
         "type" => "user",
         "uuid" => SessionStore.new_uuid(),
         "session_id" => session_id || "",
         "message" => %{"role" => "user", "content" => content},
         "parent_tool_use_id" => nil
       }}
    end
  end

  @doc "Converts ACP prompt blocks into Claude message content blocks."
  @spec prompt_content(list() | String.t() | nil) :: {:ok, list()} | {:error, String.t()}
  def prompt_content(nil), do: {:ok, [%{"type" => "text", "text" => ""}]}
  def prompt_content(text) when is_binary(text), do: {:ok, [%{"type" => "text", "text" => text}]}

  def prompt_content(blocks) when is_list(blocks) do
    blocks
    |> Enum.reduce_while({:ok, [], []}, fn block, {:ok, content_acc, context_acc} ->
      case content_block(block) do
        {:ok, {converted, context}} ->
          {:cont,
           {:ok, prepend_content(content_acc, converted), prepend_content(context_acc, context)}}

        {:ok, converted} ->
          {:cont, {:ok, prepend_content(content_acc, converted), context_acc}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, content, context} -> {:ok, Enum.reverse(content) ++ Enum.reverse(context)}
      error -> error
    end
  end

  def prompt_content(_), do: {:error, "Claude prompt must be text or a list of content blocks"}

  @doc "Builds ACP permission options for a Claude SDK permission request."
  @spec permission_options(map()) :: [map()]
  def permission_options(%{"tool_name" => "ExitPlanMode"} = request) do
    modes = MapSet.new(request["_available_modes"] || [])

    elevated =
      cond do
        MapSet.member?(modes, "auto") ->
          %{
            "optionId" => "exit-plan-auto",
            "name" => "Yes, and use auto mode",
            "kind" => "allow_always"
          }

        MapSet.member?(modes, "bypassPermissions") ->
          %{
            "optionId" => "exit-plan-bypass",
            "name" => "Yes, and bypass permissions",
            "kind" => "allow_always"
          }

        true ->
          %{
            "optionId" => "exit-plan-accept-edits",
            "name" => "Yes, auto-accept edits",
            "kind" => "allow_always"
          }
      end

    [
      elevated,
      %{
        "optionId" => "exit-plan-default",
        "name" => "Yes, manually approve edits",
        "kind" => "allow_once"
      },
      %{"optionId" => "reject", "name" => "No, keep planning", "kind" => "reject_once"}
    ]
  end

  def permission_options(%{"permission_suggestions" => suggestions}) when is_list(suggestions) do
    persistent =
      if suggestions == [] do
        []
      else
        [
          %{
            "optionId" => "allow_always",
            "name" => "Always allow",
            "kind" => "allow_always",
            "_meta" => %{"ex_mcp" => %{"claude_sdk" => %{"updatedPermissions" => suggestions}}}
          }
        ]
      end

    [%{"optionId" => "allow_once", "name" => "Allow once", "kind" => "allow_once"}] ++
      persistent ++
      [%{"optionId" => "reject_once", "name" => "Reject", "kind" => "reject_once"}]
  end

  def permission_options(_request) do
    [
      %{"optionId" => "allow_once", "name" => "Allow", "kind" => "allow_once"},
      %{"optionId" => "reject_once", "name" => "Reject", "kind" => "reject_once"}
    ]
  end

  @doc "Converts an ACP permission outcome into a Claude SDK PermissionResult."
  @spec permission_result(map(), map()) :: map()
  def permission_result(%{"outcome" => %{"outcome" => _} = nested}, request),
    do: permission_result(nested, request)

  def permission_result(%{"outcome" => "selected", "optionId" => "allow_once"}, request) do
    %{
      "behavior" => "allow",
      "updatedInput" => request["input"] || %{},
      "toolUseID" => request["tool_use_id"]
    }
    |> maybe_put("decisionClassification", "user_temporary")
  end

  def permission_result(%{"outcome" => "selected", "optionId" => "allow_always"}, request) do
    case request["permission_suggestions"] do
      suggestions when is_list(suggestions) and suggestions != [] ->
        %{
          "behavior" => "allow",
          "updatedInput" => request["input"] || %{},
          "toolUseID" => request["tool_use_id"],
          "updatedPermissions" => suggestions,
          "decisionClassification" => "user_permanent"
        }

      _ ->
        cancelled_permission(request)
    end
  end

  def permission_result(%{"outcome" => "selected", "optionId" => option_id}, request)
      when option_id in [
             "exit-plan-auto",
             "exit-plan-bypass",
             "exit-plan-accept-edits",
             "exit-plan-default"
           ] do
    mode =
      %{
        "exit-plan-auto" => "auto",
        "exit-plan-bypass" => "bypassPermissions",
        "exit-plan-accept-edits" => "acceptEdits",
        "exit-plan-default" => "default"
      }[option_id]

    if Enum.any?(permission_options(request), &(&1["optionId"] == option_id)) do
      %{
        "behavior" => "allow",
        "updatedInput" => request["input"] || %{},
        "updatedPermissions" => [
          %{"type" => "setMode", "mode" => mode, "destination" => "session"}
        ],
        "toolUseID" => request["tool_use_id"],
        "decisionClassification" =>
          if(mode == "default", do: "user_temporary", else: "user_permanent")
      }
    else
      cancelled_permission(request)
    end
  end

  def permission_result(%{"outcome" => "selected", "optionId" => option_id}, request)
      when option_id in ["reject_once", "reject"] do
    %{
      "behavior" => "deny",
      "message" =>
        if(option_id == "reject" and request["tool_name"] == "ExitPlanMode",
          do: "User chose to keep planning",
          else: request["decision_reason"] || "Permission denied"
        ),
      "interrupt" => option_id == "reject" and request["tool_name"] == "ExitPlanMode",
      "toolUseID" => request["tool_use_id"],
      "decisionClassification" => "user_reject"
    }
  end

  def permission_result(_outcome, request), do: cancelled_permission(request)

  defp cancelled_permission(request) do
    %{
      "behavior" => "deny",
      "message" => "Permission request cancelled",
      "interrupt" => true,
      "toolUseID" => request["tool_use_id"],
      "decisionClassification" => "user_reject"
    }
  end

  @doc "Builds a compact ACP tool call map for permission prompts."
  @spec permission_tool_call(map(), String.t() | nil) :: map()
  def permission_tool_call(request, cwd) do
    tool_name = request["tool_name"] || "tool"
    input = request["input"] || %{}

    tool_use_id =
      request["tool_use_id"] || request["toolUseID"] ||
        "tool_#{System.unique_integer([:positive])}"

    Arbor.ACP.Adapters.ClaudeSDK.ToolInfo.from_use(tool_name, input, tool_use_id, cwd)
    |> Map.take(["title", "kind", "content", "locations", "rawInput"])
    |> Map.put("toolCallId", tool_use_id)
    |> Map.put_new("title", request["title"] || tool_name)
  end

  defp content_block(%{"type" => "text"} = block) do
    text = rewrite_mcp_slash_command(block["text"] || "")
    {:ok, %{"type" => "text", "text" => text}}
  end

  defp content_block(%{"type" => "image", "uri" => "http" <> _ = uri}) do
    {:ok, %{"type" => "image", "source" => %{"type" => "url", "url" => uri}}}
  end

  defp content_block(%{"type" => "image"} = block) do
    {:ok,
     %{
       "type" => "image",
       "source" => %{
         "type" => "base64",
         "media_type" => block["mimeType"] || block["media_type"] || "image/png",
         "data" => block["data"] || ""
       }
     }}
  end

  defp content_block(%{"type" => "resource_link"} = block) do
    uri = block["uri"] || get_in(block, ["resource", "uri"])
    {:ok, %{"type" => "text", "text" => format_uri_as_link(block["name"] || block["title"], uri)}}
  end

  defp content_block(%{"type" => "resource"} = block) do
    resource = block["resource"] || %{}
    uri = resource["uri"] || block["uri"] || "resource"
    text = resource["text"] || block["text"] || resource["blob"] || ""

    {:ok,
     {[%{"type" => "text", "text" => format_uri_as_link(nil, uri)}],
      [%{"type" => "text", "text" => "\n<context ref=\"#{uri}\">\n#{text}\n</context>"}]}}
  end

  defp content_block(%{"type" => type}),
    do: {:error, "Claude does not support content block type=#{inspect(type)}"}

  defp content_block(block) when is_binary(block), do: {:ok, %{"type" => "text", "text" => block}}
  defp content_block(block), do: {:error, "Unsupported Claude content block: #{inspect(block)}"}

  defp rewrite_mcp_slash_command(text) when is_binary(text) do
    case Regex.run(~r/^\/mcp:([^:\s]+):(\S+)(?:\s(.*))?$/, text) do
      [_, server, command] -> "/#{server}:#{command} (MCP)"
      [_, server, command, args] -> "/#{server}:#{command} (MCP) #{args}"
      _ -> text
    end
  end

  defp format_uri_as_link(name, uri) when is_binary(name) and name != "", do: "[@#{name}](#{uri})"

  defp format_uri_as_link(_name, "file://" <> path = uri) do
    name = path |> String.trim_trailing("/") |> Path.basename()
    "[@#{name}](#{uri})"
  end

  defp format_uri_as_link(_name, uri) when is_binary(uri), do: uri
  defp format_uri_as_link(_name, nil), do: ""

  defp prepend_content(acc, items) when is_list(items), do: Enum.reverse(items) ++ acc
  defp prepend_content(acc, item), do: [item | acc]

  # Claude Code's documented CLI takes space-separated `--flag value` forms for
  # these options (the `=` form is documented only for `--debug`). A value that
  # starts with `-` would be parsed as another flag, so it is rejected. Each
  # value is converted exactly as its appender below converts it, so it cannot
  # pass this check in one form (say a charlist) and reach argv in another.
  @uuid_argv_keys [:resume, :session_id]
  @repeated_argv_keys [:additional_directories, :mcp_config_path]
  @csv_argv_keys [:allowed_tools, :disallowed_tools, :tools, :setting_sources]
  @argv_keys @uuid_argv_keys ++
               @repeated_argv_keys ++
               @csv_argv_keys ++
               [
                 :effort,
                 :max_turns,
                 :max_budget_usd,
                 :model,
                 :fallback_model,
                 :agent,
                 :resume_session_at,
                 :thinking,
                 :max_thinking_tokens,
                 :permission_mode
               ]

  defp validate_command_argv(opts) do
    Enum.find_value(@argv_keys, :ok, fn key ->
      case Keyword.get(opts, key) do
        nil -> nil
        value -> Enum.find_value(argv_strings(key, value), &argv_value_error(key, &1))
      end
    end)
  end

  defp argv_strings(key, values) when key in @repeated_argv_keys do
    values |> List.wrap() |> Enum.reject(&is_nil/1) |> Enum.map(&argv_string/1)
  end

  defp argv_strings(key, values) when key in @csv_argv_keys and is_list(values) do
    strings = Enum.map(values, &argv_string/1)

    if :not_a_string in strings, do: [:not_a_string], else: [Enum.join(strings, ",")]
  end

  defp argv_strings(_key, value), do: [argv_string(value)]

  defp argv_string(value) do
    String.Chars.to_string(value)
  rescue
    Protocol.UndefinedError -> :not_a_string
  end

  defp argv_value_error(key, :not_a_string), do: invalid(key, "must be a string")

  defp argv_value_error(key, string) when key in @uuid_argv_keys do
    if SessionStore.valid_session_id?(string),
      do: nil,
      else: invalid(key, "must be a Claude session UUID")
  end

  defp argv_value_error(key, "-" <> _rest), do: invalid(key, "must not start with '-'")
  defp argv_value_error(_key, _string), do: nil

  defp invalid(key, message), do: {:error, {:invalid_option, key, message}}

  defp append_thinking(args, opts) do
    cond do
      Keyword.has_key?(opts, :thinking) ->
        case Keyword.fetch!(opts, :thinking) do
          :disabled -> args ++ ["--thinking", "disabled"]
          :adaptive -> args ++ ["--thinking", "adaptive"]
          "disabled" -> args ++ ["--thinking", "disabled"]
          "adaptive" -> args ++ ["--thinking", "adaptive"]
          other -> args ++ ["--thinking", to_string(other)]
        end

      Keyword.get(opts, :max_thinking_tokens) == 0 ->
        args ++ ["--thinking", "disabled"]

      Keyword.get(opts, :max_thinking_tokens) ->
        args ++ ["--max-thinking-tokens", to_string(Keyword.fetch!(opts, :max_thinking_tokens))]

      true ->
        args
    end
  end

  defp append_permission_prompt(args, opts) do
    if Keyword.get(opts, :permission_prompt, true) do
      args ++ ["--permission-prompt-tool", "stdio"]
    else
      args
    end
  end

  defp append_tools(args, opts) do
    args
    |> append_csv(opts, :allowed_tools, "--allowedTools")
    |> append_csv(opts, :disallowed_tools, "--disallowedTools")
    |> append_csv(opts, :tools, "--tools")
  end

  # Only config file paths reach the command line. `ClaudeSDK.command/1`
  # turns `:mcp_servers` into a private file first (see `ClaudeSDK.MCPConfig`),
  # so server definitions and the credentials they carry never appear in argv.
  defp append_mcp_config(args, opts) do
    case opts |> Keyword.get(:mcp_config_path) |> List.wrap() do
      [] -> args
      paths -> args ++ ["--mcp-config" | Enum.map(paths, &to_string/1)]
    end
  end

  # Project and local sources would load `.claude/settings*.json` from the
  # workspace (hooks included). Default to user-only; omit the flag when the
  # host opts back into the previous "every source" behavior.
  defp append_setting_sources(args, opts) do
    if RuntimeHome.trust_workspace_config?(opts) and not Keyword.has_key?(opts, :setting_sources) do
      args
    else
      args ++
        ["--setting-sources", setting_sources_value(Keyword.get(opts, :setting_sources, "user"))]
    end
  end

  defp setting_sources_value(sources) when is_list(sources),
    do: Enum.map_join(sources, ",", &to_string/1)

  defp setting_sources_value(sources), do: to_string(sources)

  defp append_permission_mode(args, opts) do
    mode = Keyword.get(opts, :permission_mode, :default)

    case encode_permission_mode(mode) do
      nil ->
        args

      "bypassPermissions" ->
        args ++ ["--permission-mode", "bypassPermissions", "--allow-dangerously-skip-permissions"]

      encoded ->
        args ++ ["--permission-mode", encoded]
    end
  end

  defp append_extra_args(args, opts) do
    opts
    |> Keyword.get(:extra_args, [])
    |> case do
      extra when is_list(extra) -> args ++ Enum.map(extra, &to_string/1)
      _ -> args
    end
  end

  defp append_optional(args, opts, key, flag) do
    case Keyword.get(opts, key) do
      nil -> args
      value -> args ++ [flag, to_string(value)]
    end
  end

  defp append_repeated(args, opts, key, flag) do
    opts
    |> Keyword.get(key, [])
    |> List.wrap()
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(args, fn value, acc -> acc ++ [flag, to_string(value)] end)
  end

  defp append_csv(args, opts, key, flag) do
    case Keyword.get(opts, key) do
      nil -> args
      # `tools: []` is a real instruction — Claude Code's `--tools ""` disables
      # every built-in tool — whereas an empty allow/deny list means "no opinion".
      [] when key == :tools -> args ++ [flag, ""]
      [] -> args
      list when is_list(list) -> args ++ [flag, Enum.map_join(list, ",", &to_string/1)]
      "default" when key == :tools -> args ++ [flag, "default"]
      value -> args ++ [flag, to_string(value)]
    end
  end

  defp append_flag(args, opts, key, flag, default \\ false) do
    if Keyword.get(opts, key, default), do: args ++ [flag], else: args
  end

  defp encode_permission_mode(nil), do: nil
  defp encode_permission_mode(mode) when is_atom(mode), do: Map.fetch!(@permission_modes, mode)
  defp encode_permission_mode(mode) when is_binary(mode), do: mode

  defp system_prompt(nil), do: nil
  defp system_prompt(prompt) when is_list(prompt), do: prompt
  defp system_prompt(prompt) when is_binary(prompt), do: [prompt]

  defp maybe_put(map, key, value), do: MapHelpers.put_present_non_empty_list(map, key, value)
end
