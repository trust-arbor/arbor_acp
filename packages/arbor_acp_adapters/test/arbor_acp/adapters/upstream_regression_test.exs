defmodule Arbor.ACP.Adapters.UpstreamRegressionTest do
  use ExUnit.Case, async: true
  alias Arbor.ACP.Adapters.{ClaudeSDK, Codex}
  alias Arbor.ACP.Adapters.Codex.{Content, Permissions}
  alias Arbor.ACP.Adapters.ClaudeSDK.Mapper

  defp request(state, method, params) do
    {:ok, data, state} =
      Codex.translate_outbound(
        %{"id" => 5, "method" => "session/" <> method, "params" => params},
        state
      )

    {Jason.decode!(IO.iodata_to_binary(data)), state}
  end

  defp reply(state, id, result),
    do: Codex.translate_inbound(Jason.encode!(%{"id" => id, "result" => result}), state)

  test "ordinary turns inherit the thread profile and explicit workspace mode retains configured restrictions" do
    config = %{
      "sandbox_workspace_write" => %{
        "network_access" => true,
        "exclude_slash_tmp" => true,
        "exclude_tmpdir_env_var" => true,
        "writable_roots" => ["/tmp/cache"]
      }
    }

    {:ok, state} = Codex.init(workspace_roots: ["/tmp"], codex_config: config)
    {start, state} = request(state, "new", %{"cwd" => "/tmp/project"})

    {:messages, _, state} =
      reply(state, start["id"], %{
        "thread" => %{"id" => "t", "cwd" => "/tmp/project"},
        "activePermissionProfile" => %{"id" => "custom"},
        "approvalPolicy" => "never"
      })

    prompt = %{"sessionId" => "t", "prompt" => [%{"type" => "text", "text" => "test"}]}
    {turn, _} = request(state, "prompt", prompt)

    assert Map.take(
             turn["params"],
             ~w(sandboxPolicy approvalPolicy approvalsReviewer permissions)
           ) == %{}

    {:messages_and_reply, _, _, state} =
      Codex.translate_outbound(
        %{
          "id" => 4,
          "method" => "session/set_mode",
          "params" => %{"sessionId" => "t", "modeId" => "agent"}
        },
        state
      )

    {turn, _} = request(state, "prompt", prompt)

    assert %{
             "networkAccess" => true,
             "excludeSlashTmp" => true,
             "excludeTmpdirEnvVar" => true,
             "writableRoots" => ["/tmp/cache"]
           } = turn["params"]["sandboxPolicy"]
  end

  test "replay preserves embedded images and never converts plain text into an image" do
    url = "data:image/jpeg;base64,YQ=="

    item = %{
      "type" => "userMessage",
      "content" => [%{"type" => "text", "text" => url}, %{"type" => "image", "url" => url}]
    }

    assert [a, b] = Content.replay_turns("t", [%{"items" => [item]}])
    assert a["params"]["update"]["content"] == %{"type" => "text", "text" => url}

    assert b["params"]["update"]["content"] == %{
             "type" => "image",
             "mimeType" => "image/jpeg",
             "data" => "YQ=="
           }

    assert b["params"]["update"]["_meta"]["ex_mcp"]["replay"]
  end

  test "command start, approval and replay agree on the exact command" do
    cmd = "/bin/sh -lc 'cat first; cat second'"
    item = %{"type" => "commandExecution", "id" => "c", "command" => cmd}
    [start] = Content.item_started("t", item, %{})

    approval =
      Permissions.permission_tool_call("item/commandExecution/requestApproval", %{
        "itemId" => "c",
        "command" => cmd
      })

    [history] = Content.replay_turns("t", [%{"items" => [item]}])

    for update <- [start["params"]["update"], approval, history["params"]["update"]] do
      assert update["rawInput"]["command"] == cmd
    end
  end

  test "child history without effort is replayed only for a verified child" do
    {:ok, state} = Codex.init(workspace_roots: ["/tmp"], allow_unbound_threads: true)
    {read, state} = request(state, "load", %{"sessionId" => "t", "cwd" => "/tmp/project"})
    {:skip_and_write, _, state} = reply(state, read["id"], %{"thread" => %{"id" => "t"}})

    item = %{
      "type" => "subAgentActivity",
      "id" => "a",
      "agentThreadId" => "child",
      "model" => "child-model",
      "kind" => "spawned"
    }

    parent = %{"id" => "t", "cwd" => "/tmp/project", "turns" => [%{"items" => [item]}]}
    assert {:skip_and_write, data, state} = reply(state, 2, %{"thread" => parent})
    child_read = Jason.decode!(IO.iodata_to_binary(data))
    assert child_read["params"]["threadId"] == "child"

    child = %{
      "id" => "child",
      "parentThreadId" => "t",
      "cwd" => "/tmp/project",
      "turns" => [%{"items" => [%{"type" => "agentMessage", "text" => "Saved child answer"}]}]
    }

    assert {:messages, [update, %{"id" => 5}], _} =
             reply(state, child_read["id"], %{"thread" => child})

    assert update["params"]["update"]["content"]["text"] == "Saved child answer"
    assert update["params"]["update"]["_meta"]["codex"]["model"] == "child-model"

    assert {:messages, [%{"id" => 5}], _} =
             reply(state, child_read["id"], %{"thread" => %{child | "parentThreadId" => "other"}})
  end

  test "Claude tool errors keep Markdown fences literal and raw output intact" do
    {:ok, state} = ClaudeSDK.init(managed: false)
    text = "failed\n```\n# heading"

    result = %{
      "type" => "tool_result",
      "tool_use_id" => "x",
      "is_error" => true,
      "content" => text
    }

    {[message], [], _} =
      Mapper.reduce_message(%{"type" => "user", "message" => %{"content" => [result]}}, state)

    update = message["params"]["update"]
    assert update["rawOutput"] == text
    assert hd(update["content"])["content"]["text"] == "failed\n\\```\n# heading"
  end

  test "Claude preview never calls the reader outside the session workspace" do
    {:ok, state} =
      ClaudeSDK.init(
        managed: false,
        cwd: "/tmp/project",
        write_preview: fn _ -> send(self(), :read) end
      )

    request = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Write",
      "input" => %{"file_path" => "../other", "content" => "new"}
    }

    Mapper.reduce_message(
      %{"type" => "control_request", "request_id" => "r", "request" => request},
      state
    )

    refute_received :read
  end

  @tag :tmp_dir
  test "Claude Write preview shows authorized old text with CRLF normalized", %{tmp_dir: root} do
    path = Path.join(root, "file")
    File.write!(path, "old\r\n")
    {:ok, state} = ClaudeSDK.init(managed: false, cwd: root, write_preview: &File.read/1)

    request = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Write",
      "tool_use_id" => "id",
      "input" => %{"file_path" => path, "content" => "new"}
    }

    {messages, [], _} =
      Mapper.reduce_message(
        %{"type" => "control_request", "request_id" => "r", "request" => request},
        state
      )

    assert [%{"oldText" => "old\n", "newText" => "new"}] =
             List.last(messages)["params"]["toolCall"]["content"]
  end
end
