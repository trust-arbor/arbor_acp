defmodule Arbor.ACP.Adapters.ClaudeSDK.ToolInfo do
  @moduledoc false

  alias Arbor.ACP.AdapterSupport.WorkspacePath

  # Pure Claude tool-use to ACP tool-call metadata conversion.
  #
  # Tool input is written by the model, so any field can be missing or of the
  # wrong type (`{"file_path": 12345}`). A field that is not usable is treated
  # as absent; this module must never raise on it.

  @tool_kinds %{
    "Read" => "read",
    "Write" => "edit",
    "Edit" => "edit",
    "MultiEdit" => "edit",
    "NotebookEdit" => "edit",
    "Bash" => "execute",
    "Grep" => "search",
    "Glob" => "search",
    "WebFetch" => "fetch",
    "WebSearch" => "search",
    "Agent" => "think",
    "Task" => "think",
    "TodoRead" => "read",
    "TodoWrite" => "think"
  }

  @doc "Converts a Claude tool use into ACP tool-call fields."
  @spec from_use(String.t(), map(), String.t() | nil, String.t() | nil) :: map()
  def from_use(name, input, id, cwd) do
    name = if is_binary(name) and name != "", do: name, else: "tool"
    fields = if is_map(input), do: input, else: %{}

    name
    |> do_from_use(fields, id, cwd)
    |> Map.put_new("kind", Map.get(@tool_kinds, name, "other"))
    |> Map.put_new("rawInput", input || %{})
    |> compact()
  end

  @doc "Converts Claude TodoWrite input into ACP plan entries."
  @spec plan_entries(map()) :: [map()]
  def plan_entries(%{"todos" => todos}) when is_list(todos) do
    for todo <- todos, is_map(todo) do
      %{
        "content" => string_field(todo, ["content", "text", "title"]) || "",
        "priority" => plan_priority(todo["priority"]),
        "status" => plan_status(todo["status"])
      }
    end
  end

  def plan_entries(_), do: []

  defp do_from_use("Read", input, _id, cwd) do
    path = string_field(input, ["file_path", "path"])
    line = if is_integer(input["offset"]) and input["offset"] >= 0, do: input["offset"], else: 1

    %{
      "title" => "Read #{display_path(path, cwd)}#{format_line_suffix(input)}",
      "kind" => "read",
      "locations" => if(path, do: [%{"path" => path, "line" => line}], else: [])
    }
  end

  # Claude Code accepts `path` for `file_path`, and `file_text` or
  # `file_content` for `content` (claude-agent-acp WRITE_CONTENT_KEYS). The
  # canonical key wins when several spellings are present.
  defp do_from_use("Write", input, _id, cwd) do
    path = string_field(input, ["file_path", "path"])
    content = input["content"] || input["file_text"] || input["file_content"]

    %{
      "title" => "Write #{display_path(path, cwd)}",
      "kind" => "edit",
      "content" =>
        if(path && is_binary(content),
          do: [
            %{"type" => "diff", "path" => path, "oldText" => nil, "newText" => content}
          ],
          else: []
        ),
      "locations" => if(path, do: [%{"path" => path, "line" => 1}], else: [])
    }
  end

  defp do_from_use("Edit", input, _id, cwd) do
    path = string_field(input, ["file_path", "path"])

    %{
      "title" => "Edit #{display_path(path, cwd)}",
      "kind" => "edit",
      "content" =>
        if(path && is_binary(input["old_string"]) && is_binary(input["new_string"]),
          do: [
            %{
              "type" => "diff",
              "path" => path,
              "oldText" => input["old_string"],
              "newText" => input["new_string"]
            }
          ],
          else: []
        ),
      "locations" => if(path, do: [%{"path" => path, "line" => 1}], else: [])
    }
  end

  defp do_from_use("MultiEdit", input, _id, cwd) do
    path = string_field(input, ["file_path", "path"])
    edits = if is_list(input["edits"]), do: input["edits"], else: []

    %{
      "title" => "Edit #{display_path(path, cwd)}",
      "kind" => "edit",
      "content" =>
        for %{"old_string" => old_text, "new_string" => new_text} <- edits,
            path && is_binary(old_text) && is_binary(new_text) do
          %{"type" => "diff", "path" => path, "oldText" => old_text, "newText" => new_text}
        end,
      "locations" => if(path, do: [%{"path" => path, "line" => 1}], else: [])
    }
  end

  defp do_from_use("Bash", input, id, _cwd) do
    command = string_field(input, ["command"]) || ""

    %{
      "title" => if(command != "", do: truncate(command, 80), else: "Terminal"),
      "kind" => "execute",
      "content" => [%{"type" => "terminal", "terminalId" => id}],
      "_meta" => %{
        "terminal_info" => %{"terminal_id" => id},
        "ex_mcp" => %{"claude_sdk" => %{"terminal" => true, "command" => command}}
      }
    }
  end

  defp do_from_use("Grep", input, _id, _cwd) do
    pattern = string_field(input, ["pattern"]) || ""

    %{
      "title" => "Search: #{truncate(pattern, 60)}",
      "kind" => "search",
      "content" => text_content(pattern)
    }
  end

  defp do_from_use("Glob", input, _id, _cwd) do
    %{"title" => "Find: #{truncate(input["pattern"] || "", 60)}", "kind" => "search"}
  end

  defp do_from_use("WebFetch", input, _id, _cwd) do
    url = string_field(input, ["url"]) || ""
    %{"title" => "Fetch: #{truncate(url, 80)}", "kind" => "fetch", "content" => text_content(url)}
  end

  defp do_from_use("WebSearch", input, _id, _cwd) do
    %{"title" => "Search: #{truncate(input["query"] || "", 60)}", "kind" => "search"}
  end

  defp do_from_use("TodoWrite", input, _id, _cwd) do
    count = input |> plan_entries() |> length()
    %{"title" => "Update plan#{if count > 0, do: " (#{count})", else: ""}", "kind" => "think"}
  end

  defp do_from_use(name, input, _id, _cwd) when name in ["Agent", "Task"] do
    desc = string_field(input, ["description", "prompt"]) || "Task"

    %{
      "title" => truncate(desc, 80),
      "kind" => "think",
      "content" => text_content(string_field(input, ["prompt"]))
    }
  end

  defp do_from_use(name, _input, _id, _cwd) do
    %{"title" => name, "kind" => Map.get(@tool_kinds, name, "other")}
  end

  # The first of `keys` holding a non-empty string, or nil.
  defp string_field(map, keys) do
    Enum.find_value(keys, fn key ->
      case map[key] do
        value when is_binary(value) and value != "" -> value
        _missing_or_unusable -> nil
      end
    end)
  end

  defp text_content(nil), do: []
  defp text_content(""), do: []

  defp text_content(text) do
    [%{"type" => "content", "content" => %{"type" => "text", "text" => text}}]
  end

  defp display_path(nil, _cwd), do: "File"

  defp display_path(path, cwd) when is_binary(path) and is_binary(cwd) do
    resolved_cwd = WorkspacePath.canonical(cwd)
    resolved_path = WorkspacePath.canonical(path)

    if String.starts_with?(resolved_path, resolved_cwd <> "/") do
      Path.relative_to(resolved_path, resolved_cwd)
    else
      Path.basename(path)
    end
  end

  defp display_path(path, _cwd) when is_binary(path), do: Path.basename(path)

  defp format_line_suffix(%{"limit" => limit, "offset" => offset})
       when is_integer(limit) and limit > 0 and is_integer(offset) do
    " (#{offset}-#{offset + limit - 1})"
  end

  defp format_line_suffix(%{"offset" => offset}) when is_integer(offset) and offset > 1 do
    " (from line #{offset})"
  end

  defp format_line_suffix(_), do: ""

  defp plan_priority(priority) when priority in ["high", "medium", "low"], do: priority
  defp plan_priority(_priority), do: "medium"

  defp plan_status("completed"), do: "completed"
  defp plan_status("done"), do: "completed"
  defp plan_status("in_progress"), do: "in_progress"
  defp plan_status("active"), do: "in_progress"
  defp plan_status(_), do: "pending"

  defp truncate(str, max) when is_binary(str) and byte_size(str) > max do
    String.slice(str, 0, max) <> "..."
  end

  defp truncate(str, _max) when is_binary(str), do: str
  defp truncate(_, _), do: ""

  defp compact(map) do
    map
    |> Enum.reject(fn {_key, value} -> value in [nil, [], %{}] end)
    |> Map.new()
  end
end
