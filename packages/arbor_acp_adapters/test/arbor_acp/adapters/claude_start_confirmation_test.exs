defmodule Arbor.ACP.Adapters.ClaudeStartConfirmationTest do
  use ExUnit.Case, async: true

  alias Arbor.ACP.AdapterBridge
  alias Arbor.ACP.Adapters.ClaudeSDK
  alias Arbor.ACP.AdapterSupport.Subprocess
  alias Arbor.ACP.TestSupport.ClaudeStart

  @uuid "123e4567-e89b-12d3-a456-426614174000"

  setup do
    root = Path.join(System.tmp_dir!(), "claude_start_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  # A stand-in CLI that never answers, so each test plays Claude's lines.
  defp silent_state(root) do
    cli = Path.join(root, "claude")
    File.write!(cli, "#!/bin/sh\nwhile IFS= read -r _line; do :; done\n")
    File.chmod!(cli, 0o755)

    {:ok, state} =
      ClaudeSDK.init(cwd: root, cli_path: cli, claude_config_dir: Path.join(root, "config"))

    state
  end

  defp request(id, method, params), do: %{"id" => id, "method" => method, "params" => params}

  defp new_session(state, root, id \\ 1) do
    assert {:ok, :pending, state} =
             ClaudeSDK.translate_outbound(
               request(id, "session/new", %{"cwd" => root, "sessionId" => "s"}),
               state
             )

    {Map.fetch!(state.pending_starts, "s"), state}
  end

  describe "session/new reply" do
    test "is held until Claude has answered initialize and get_settings", %{root: root} do
      {start, state} = new_session(silent_state(root), root)

      assert {:skip, state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.init_id))

      assert Map.has_key?(state.pending_starts, "s")

      assert {:messages, [reply | _updates], state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.settings_id))

      assert %{"id" => 1, "result" => %{"sessionId" => "s"} = result} = reply
      assert %{"availableModes" => [_ | _]} = result["modes"]
      assert [_ | _] = result["configOptions"]
      assert state.pending_starts == %{}
      assert Map.has_key?(state.session_processes, "s")
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "session updates that arrive first are delivered after the reply", %{root: root} do
      {start, state} = new_session(silent_state(root), root)

      init =
        ClaudeStart.control_success(start.init_id, %{
          "commands" => [%{"name" => "review", "description" => "Review the change"}]
        })

      assert {:skip, state} = ClaudeStart.frame(state, "s", init)

      assert {:messages, [reply | updates], state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.settings_id))

      assert reply["id"] == 1
      assert [_ | _] = updates
      assert Enum.all?(updates, &(&1["method"] == "session/update"))
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "is answered when the settings report precedes initialize", %{root: root} do
      {start, state} = new_session(silent_state(root), root)

      assert {:skip, state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.settings_id))

      assert {:messages, [%{"id" => 1, "result" => %{"sessionId" => "s"}} | _], state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.init_id))

      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a CLI that does not know get_settings still starts", %{root: root} do
      {start, state} = new_session(silent_state(root), root)

      unsupported = %{
        "type" => "control_response",
        "response" => %{
          "subtype" => "error",
          "request_id" => start.settings_id,
          "error" => "Unsupported control request subtype: get_settings"
        }
      }

      assert {:skip, state} = ClaudeStart.frame(state, "s", unsupported)

      assert {:messages, [%{"id" => 1, "result" => %{"sessionId" => "s"}} | _], state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.init_id))

      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end
  end

  describe "a start Claude Code does not complete" do
    test "skipped settings files fail session/new and close the process", %{root: root} do
      {start, state} = new_session(silent_state(root), root)

      assert {:skip, state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.init_id))

      report =
        ClaudeStart.control_success(start.settings_id, %{
          "effective" => %{"secret" => "not for the client"},
          "errors" => [
            %{
              "file" => "/home/u/.claude/settings.json",
              "path" => "",
              "message" => "Invalid or malformed JSON"
            },
            %{
              "file" => "/etc/claude/managed.json",
              "path" => "permissions.deny",
              "message" => "Expected array"
            }
          ]
        })

      assert {:messages, [%{"id" => 1, "error" => error}], state} =
               ClaudeStart.frame(state, "s", report)

      assert error["code"] == -32_603
      assert error["message"] =~ "/home/u/.claude/settings.json (Invalid or malformed JSON)"
      assert error["message"] =~ "/etc/claude/managed.json (permissions.deny: Expected array)"
      assert [%{"file" => "/home/u/.claude/settings.json"}, _] = error["data"]["settingsErrors"]
      refute inspect(error) =~ "not for the client"

      refute Map.has_key?(state.session_processes, "s")
      assert state.pending_starts == %{}

      assert {:error, "Unknown Claude session", _state} =
               ClaudeSDK.translate_outbound(
                 request(2, "session/prompt", %{"sessionId" => "s", "prompt" => "hi"}),
                 state
               )

      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a rejected initialize fails session/new", %{root: root} do
      {start, state} = new_session(silent_state(root), root)

      rejected = %{
        "type" => "control_response",
        "response" => %{
          "subtype" => "error",
          "request_id" => start.init_id,
          "error" => "organization policy forbids this model"
        }
      }

      assert {:messages, [%{"id" => 1, "error" => %{"message" => message}}], state} =
               ClaudeStart.frame(state, "s", rejected)

      assert message =~ "organization policy forbids this model"
      refute Map.has_key?(state.session_processes, "s")
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "an exit before the start is confirmed fails session/new with Claude's own words",
         %{root: root} do
      {_start, state} = new_session(silent_state(root), root)
      handle = state.session_processes["s"].handle

      assert {:skip, state} =
               ClaudeStart.frame(
                 state,
                 "s",
                 "Error: MCP servers are disabled by your administrator"
               )

      closed = {:arbor_rpc, Subprocess.identity(handle), {:closed, {:exit_status, 1}, ""}}

      assert {:messages, [%{"id" => 1, "error" => %{"message" => message}}], state} =
               ClaudeSDK.handle_adapter_message(closed, state)

      assert message =~ "Claude Code stopped before the session started"
      assert message =~ "MCP servers are disabled by your administrator"
      refute Map.has_key?(state.session_processes, "s")
      assert state.pending_starts == %{}
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "closing a session that is still starting answers its session/new", %{root: root} do
      {_start, state} = new_session(silent_state(root), root)

      result =
        ClaudeSDK.translate_outbound(request(2, "session/close", %{"sessionId" => "s"}), state)

      messages =
        case result do
          {:messages_and_reply, messages, _reply, _state} -> messages
          {:messages, messages, _state} -> messages
        end

      assert [%{"id" => 1, "error" => %{"message" => message}}] =
               Enum.filter(messages, &(&1["id"] == 1))

      assert message =~ "stopped before the session started"
      state = elem(result, tuple_size(result) - 1)
      assert state.pending_starts == %{}
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a second start for a session that is still starting is refused", %{root: root} do
      state = silent_state(root)
      config = state.opts[:claude_config_dir]
      store = Arbor.ACP.Adapters.ClaudeSDK.SessionStore
      cwd = Arbor.ACP.AdapterSupport.WorkspacePath.canonical(root)
      dir = Path.join([config, "projects", store.project_key(cwd)])
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, @uuid <> ".jsonl"),
        Jason.encode!(%{
          "sessionId" => @uuid,
          "cwd" => cwd,
          "type" => "user",
          "message" => %{"role" => "user", "content" => "earlier"}
        }) <> "\n"
      )

      resume = %{"sessionId" => @uuid, "cwd" => root}

      assert {:ok, :pending, state} =
               ClaudeSDK.translate_outbound(request(1, "session/resume", resume), state)

      assert {:error, "Claude session is still starting", state} =
               ClaudeSDK.translate_outbound(request(2, "session/resume", resume), state)

      assert %{request: %{id: 1}} = state.pending_starts[@uuid]
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end
  end

  describe "through the bridge" do
    defp start_bridge(root, cli) do
      {:ok, bridge} =
        AdapterBridge.start_link(
          adapter: ClaudeSDK,
          adapter_opts: [
            cli_path: cli,
            cwd: root,
            workspace_roots: [root],
            claude_config_dir: Path.join(root, "config")
          ]
        )

      send_request(bridge, 1, "initialize", %{"protocolVersion" => 1, "clientCapabilities" => %{}})

      assert %{"result" => _} = receive_response(bridge, 1)
      bridge
    end

    defp send_request(bridge, id, method, params) do
      message = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
      assert :ok = AdapterBridge.send_message(bridge, Jason.encode!(message))
    end

    defp receive_response(bridge, id) do
      case AdapterBridge.receive_message(bridge, 5_000) do
        {:ok, raw} ->
          message = Jason.decode!(raw)

          if message["id"] == id and not Map.has_key?(message, "method"),
            do: message,
            else: receive_response(bridge, id)

        {:error, reason} ->
          flunk("expected a response for #{id}, got #{inspect(reason)}")
      end
    end

    test "session/new succeeds once the CLI has confirmed the start", %{root: root} do
      bridge = start_bridge(root, ClaudeStart.write_cli(Path.join(root, "claude")))

      try do
        send_request(bridge, 2, "session/new", %{"cwd" => root, "sessionId" => "s"})

        assert %{"result" => %{"sessionId" => "s", "modes" => %{}, "configOptions" => [_ | _]}} =
                 receive_response(bridge, 2)
      after
        AdapterBridge.close(bridge)
      end
    end

    test "session/new fails when the CLI refuses to start", %{root: root} do
      cli = Path.join(root, "claude")

      File.write!(cli, """
      #!/bin/sh
      echo "Error: this launch names MCP servers, which your administrator has disabled" >&2
      exit 1
      """)

      File.chmod!(cli, 0o755)
      bridge = start_bridge(root, cli)

      try do
        send_request(bridge, 2, "session/new", %{"cwd" => root, "sessionId" => "s"})
        assert %{"error" => %{"message" => message}} = receive_response(bridge, 2)
        assert message =~ "Claude Code stopped before the session started"
        assert message =~ "your administrator has disabled"

        send_request(bridge, 3, "session/prompt", %{
          "sessionId" => "s",
          "prompt" => [%{"type" => "text", "text" => "hi"}]
        })

        assert %{"error" => _} = receive_response(bridge, 3)
      after
        AdapterBridge.close(bridge)
      end
    end

    test "session/new fails when the CLI skipped a settings file", %{root: root} do
      settings =
        ~s({"errors":[{"file":"/tmp/settings.json","path":"","message":"Invalid or malformed JSON"}]})

      bridge =
        start_bridge(root, ClaudeStart.write_cli(Path.join(root, "claude"), settings: settings))

      try do
        send_request(bridge, 2, "session/new", %{"cwd" => root, "sessionId" => "s"})
        assert %{"error" => error} = receive_response(bridge, 2)
        assert error["message"] =~ "/tmp/settings.json (Invalid or malformed JSON)"
        assert [%{"file" => "/tmp/settings.json"}] = error["data"]["settingsErrors"]
      after
        AdapterBridge.close(bridge)
      end
    end
  end
end
