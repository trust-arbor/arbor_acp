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

  # A stored transcript, so `session/load` and `session/resume` have history.
  defp write_history(state, root) do
    store = Arbor.ACP.Adapters.ClaudeSDK.SessionStore
    cwd = Arbor.ACP.AdapterSupport.WorkspacePath.canonical(root)
    dir = Path.join([state.opts[:claude_config_dir], "projects", store.project_key(cwd)])
    File.mkdir_p!(dir)
    path = Path.join(dir, @uuid <> ".jsonl")

    File.write!(
      path,
      Jason.encode!(%{
        "sessionId" => @uuid,
        "cwd" => cwd,
        "type" => "user",
        "message" => %{"role" => "user", "content" => "earlier"}
      }) <> "\n"
    )

    path
  end

  defp new_session(state, root, id \\ 1) do
    assert {:ok, :pending, state} =
             ClaudeSDK.translate_outbound(
               request(id, "session/new", %{"cwd" => root, "sessionId" => "s"}),
               state
             )

    {Map.fetch!(state.pending_starts, "s"), state}
  end

  describe "session/new reply" do
    test "fresh model follows applied settings in either response order", %{root: root} do
      models = [
        %{"value" => "default", "resolvedModel" => "a"},
        %{"value" => "opus", "resolvedModel" => "b"}
      ]

      for {applied, expected} <- [{"a", "default"}, {"b", "opus"}], reverse <- [true, false] do
        {start, state} = new_session(silent_state(root), root)
        init = ClaudeStart.control_success(start.init_id, %{"models" => models})

        settings =
          ClaudeStart.control_success(start.settings_id, %{"applied" => %{"model" => applied}})

        [first, last] = if reverse, do: [settings, init], else: [init, settings]
        assert {:skip, state} = ClaudeStart.frame(state, "s", first)
        assert {:messages, [reply | updates], state} = ClaudeStart.frame(state, "s", last)
        options = reply["result"]["configOptions"]
        assert Enum.find(options, &(&1["id"] == "model"))["currentValue"] == expected
        assert Enum.any?(updates, &(get_in(&1, ["params", "update", "configOptions"]) == options))
        assert {:ok, _} = ClaudeSDK.shutdown(state)
      end
    end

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

    test "a second start for a session that is still starting is refused and changes nothing",
         %{root: root} do
      state = silent_state(root)
      write_history(state, root)
      other = Path.join(root, "other")
      File.mkdir_p!(other)

      first = %{
        "sessionId" => @uuid,
        "cwd" => root,
        "_meta" => %{
          "claudeCode" => %{"options" => %{"allowDangerouslySkipPermissions" => false}}
        }
      }

      assert {:ok, :pending, state} =
               ClaudeSDK.translate_outbound(request(1, "session/resume", first), state)

      before = state.session_processes[@uuid].fields
      assert before.bypass_allowed? == false

      assert {:error, "Claude session is still starting", state} =
               ClaudeSDK.translate_outbound(
                 request(2, "session/resume", %{"sessionId" => @uuid, "cwd" => other}),
                 state
               )

      assert %{request: %{id: 1}} = state.pending_starts[@uuid]
      assert state.session_processes[@uuid].fields == before
      assert state.bypass_allowed? == false
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "output that is not valid UTF-8 still yields an encodable error", %{root: root} do
      {_start, state} = new_session(silent_state(root), root)
      handle = state.session_processes["s"].handle

      assert {:skip, state} = ClaudeStart.frame(state, "s", <<"Error: caf", 233, " is missing">>)
      assert {:skip, state} = ClaudeStart.frame(state, "s", String.duplicate("x", 5_000))

      closed = {:arbor_rpc, Subprocess.identity(handle), {:closed, {:exit_status, 1}, ""}}

      assert {:messages, [%{"id" => 1, "error" => %{"message" => message}} = reply], state} =
               ClaudeSDK.handle_adapter_message(closed, state)

      assert message =~ "Error: caf? is missing"
      assert byte_size(message) < 1_000
      assert {:ok, _json} = Jason.encode(reply)
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a settings report this adapter cannot read still fails the start", %{root: root} do
      for errors <- [["settings.json is invalid"], %{"file" => "/x/settings.json"}, [7]] do
        {start, state} = new_session(silent_state(root), root)

        assert {:skip, state} =
                 ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.init_id))

        report = ClaudeStart.control_success(start.settings_id, %{"errors" => errors})

        assert {:messages, [%{"id" => 1, "error" => error} = reply], state} =
                 ClaudeStart.frame(state, "s", report)

        assert error["message"] =~ "Claude Code skipped"
        assert [%{"file" => _, "path" => _, "message" => _} | _] = error["data"]["settingsErrors"]
        assert {:ok, _json} = Jason.encode(reply)
        refute Map.has_key?(state.session_processes, "s")
        assert {:ok, _} = ClaudeSDK.shutdown(state)
      end
    end

    test "a failure reported in the last unterminated line is the reason given", %{root: root} do
      {start, state} = new_session(silent_state(root), root)
      handle = state.session_processes["s"].handle

      init =
        ClaudeStart.control_success(start.init_id, %{
          "commands" => [%{"name" => "review", "description" => "Review the change"}]
        })

      report =
        ClaudeStart.control_success(start.settings_id, %{
          "errors" => [%{"file" => "/x/settings.json", "path" => "", "message" => "Invalid"}]
        })

      remainder = Jason.encode!(init) <> "\n" <> Jason.encode!(report)
      closed = {:arbor_rpc, Subprocess.identity(handle), {:closed, :normal, remainder}}

      # Nothing but the failure: the client was never given this session id.
      assert {:messages, [%{"id" => 1, "error" => %{"message" => message}}], state} =
               ClaudeSDK.handle_adapter_message(closed, state)

      assert message =~ "/x/settings.json (Invalid)"
      assert state.pending_starts == %{}
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a start that is never confirmed fails at its deadline", %{root: root} do
      {start, state} = new_session(silent_state(root), root)

      assert {:skip, state} =
               ClaudeStart.frame(state, "s", ClaudeStart.control_success(start.init_id))

      # A deadline left over from an earlier start of the same session is ignored.
      assert {:skip, state} =
               ClaudeSDK.handle_adapter_message({:claude_start_timeout, "s", "stale"}, state)

      assert Map.has_key?(state.pending_starts, "s")

      assert {:messages, [%{"id" => 1, "error" => %{"message" => message}}], state} =
               ClaudeSDK.handle_adapter_message(
                 {:claude_start_timeout, "s", start.init_id},
                 state
               )

      assert message =~ "did not confirm the session start in time"
      refute Map.has_key?(state.session_processes, "s")
      assert state.pending_starts == %{}
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "the deadline is armed for the configured time and disarmed once confirmed",
         %{root: root} do
      cli = Path.join(root, "claude")
      File.write!(cli, "#!/bin/sh\nwhile IFS= read -r _line; do :; done\n")
      File.chmod!(cli, 0o755)

      {:ok, state} =
        ClaudeSDK.init(
          cwd: root,
          cli_path: cli,
          claude_config_dir: Path.join(root, "config"),
          start_timeout: 1
        )

      {start, state} = new_session(state, root)
      init_id = start.init_id
      assert_receive {:claude_start_timeout, "s", ^init_id}

      assert {:ok, _} = ClaudeSDK.shutdown(state)

      {:ok, state} =
        ClaudeSDK.init(cwd: root, cli_path: cli, claude_config_dir: Path.join(root, "config"))

      {start, state} = new_session(state, root)
      state = ClaudeStart.confirm_all(state)
      assert Process.read_timer(start.timer) == false
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end
  end

  describe "session/load and session/resume" do
    test "session/load replays history at once and holds its reply", %{root: root} do
      state = silent_state(root)
      write_history(state, root)

      assert {:messages, history, state} =
               ClaudeSDK.translate_outbound(
                 request(1, "session/load", %{"sessionId" => @uuid, "cwd" => root}),
                 state
               )

      assert [_ | _] = history
      assert Enum.all?(history, &(&1["method"] == "session/update"))
      start = Map.fetch!(state.pending_starts, @uuid)
      assert %{id: 1} = start.request

      assert {:skip, state} =
               ClaudeStart.frame(state, @uuid, ClaudeStart.control_success(start.init_id))

      assert {:messages, [%{"id" => 1, "result" => %{"sessionId" => @uuid}} | _], state} =
               ClaudeStart.frame(state, @uuid, ClaudeStart.control_success(start.settings_id))

      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a resume refused over settings keeps the stored history", %{root: root} do
      state = silent_state(root)
      transcript = write_history(state, root)

      assert {:ok, :pending, state} =
               ClaudeSDK.translate_outbound(
                 request(1, "session/resume", %{"sessionId" => @uuid, "cwd" => root}),
                 state
               )

      start = Map.fetch!(state.pending_starts, @uuid)

      report =
        ClaudeStart.control_success(start.settings_id, %{
          "errors" => [%{"file" => "/x/settings.json", "path" => "", "message" => "Invalid"}]
        })

      assert {:messages, [%{"id" => 1, "error" => _}], state} =
               ClaudeStart.frame(state, @uuid, report)

      refute Map.has_key?(state.session_processes, @uuid)
      assert File.exists?(transcript)
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end
  end

  describe "session/fork" do
    defp fork(state, root, id \\ 7) do
      transcript = write_history(state, root)

      assert {:pending, state} =
               ClaudeSDK.fork_session(%{"sessionId" => @uuid, "cwd" => root}, id, state)

      [{forked_id, start}] = Map.to_list(state.pending_starts)
      copy = Path.join(Path.dirname(transcript), forked_id <> ".jsonl")
      assert File.exists?(copy)
      %{state: state, forked_id: forked_id, start: start, transcript: transcript, copy: copy}
    end

    test "the reply is held until Claude has confirmed the fork's start", %{root: root} do
      %{state: state, forked_id: forked_id, start: start, copy: copy} =
        fork(silent_state(root), root)

      assert %{id: 7} = start.request

      assert {:skip, state} =
               ClaudeStart.frame(state, forked_id, ClaudeStart.control_success(start.init_id))

      assert {:messages, [reply | _updates], state} =
               ClaudeStart.frame(state, forked_id, ClaudeStart.control_success(start.settings_id))

      assert %{"id" => 7, "result" => %{"sessionId" => ^forked_id} = result} = reply
      assert %{"availableModes" => [_ | _]} = result["modes"]
      assert [_ | _] = result["configOptions"]
      assert state.pending_starts == %{}
      assert Map.has_key?(state.session_processes, forked_id)
      assert File.exists?(copy)
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a fork refused over settings fails the request and removes the copy", %{root: root} do
      %{state: state, forked_id: forked_id, start: start, transcript: transcript, copy: copy} =
        fork(silent_state(root), root)

      report =
        ClaudeStart.control_success(start.settings_id, %{
          "errors" => [%{"file" => "/x/settings.json", "path" => "", "message" => "Invalid"}]
        })

      assert {:messages, [%{"id" => 7, "error" => error}], state} =
               ClaudeStart.frame(state, forked_id, report)

      assert error["message"] =~ "/x/settings.json (Invalid)"
      refute Map.has_key?(state.session_processes, forked_id)
      assert state.pending_starts == %{}
      refute File.exists?(copy)
      assert File.exists?(transcript)
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "a fork that is never confirmed fails at its deadline", %{root: root} do
      %{state: state, forked_id: forked_id, start: start, copy: copy} =
        fork(silent_state(root), root)

      assert {:messages, [%{"id" => 7, "error" => error}], state} =
               ClaudeSDK.handle_adapter_message(
                 {:claude_start_timeout, forked_id, start.init_id},
                 state
               )

      assert error["message"] =~ "did not confirm the session start in time"
      refute Map.has_key?(state.session_processes, forked_id)
      refute File.exists?(copy)
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "fork_session/2 still answers at once and keeps the copy if the start fails",
         %{root: root} do
      state = silent_state(root)
      transcript = write_history(state, root)

      assert {:ok, %{"sessionId" => forked_id}, state} =
               ClaudeSDK.fork_session(%{"sessionId" => @uuid, "cwd" => root}, state)

      start = Map.fetch!(state.pending_starts, forked_id)
      assert start.request == nil

      report =
        ClaudeStart.control_success(start.settings_id, %{
          "errors" => [%{"file" => "/x/settings.json", "path" => "", "message" => "Invalid"}]
        })

      assert {:skip, state} = ClaudeStart.frame(state, forked_id, report)
      refute Map.has_key?(state.session_processes, forked_id)
      assert File.exists?(Path.join(Path.dirname(transcript), forked_id <> ".jsonl"))
      assert {:ok, _} = ClaudeSDK.shutdown(state)
    end

    test "an unmanaged adapter answers the fork at once", %{root: root} do
      {:ok, state} =
        ClaudeSDK.init(cwd: root, managed: false, claude_config_dir: Path.join(root, "config"))

      write_history(state, root)

      assert {:ok, %{"sessionId" => forked_id}, state} =
               ClaudeSDK.fork_session(%{"sessionId" => @uuid, "cwd" => root}, 7, state)

      assert is_binary(forked_id)
      assert state.pending_starts == %{}
    end
  end

  describe "through the bridge" do
    defp start_bridge(root, cli, opts \\ []) do
      {:ok, bridge} =
        AdapterBridge.start_link(
          adapter: ClaudeSDK,
          adapter_opts:
            [
              cli_path: cli,
              cwd: root,
              workspace_roots: [root],
              claude_config_dir: Path.join(root, "config")
            ] ++ opts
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

      # Reads the first request before refusing, so the adapter's writes
      # always reach a live process.
      File.write!(cli, """
      #!/bin/sh
      IFS= read -r _line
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

    test "session/new fails at the deadline when the CLI never confirms the start",
         %{root: root} do
      cli = Path.join(root, "claude")
      # Answers `initialize` only, as a CLI that ignores `get_settings` would.
      File.write!(cli, """
      #!/bin/sh
      while IFS= read -r line; do
        id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
        case "$line" in
          *'"subtype":"initialize"'*)
            printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\\n' "$id" ;;
        esac
      done
      """)

      File.chmod!(cli, 0o755)
      bridge = start_bridge(root, cli, start_timeout: 200)

      try do
        send_request(bridge, 2, "session/new", %{"cwd" => root, "sessionId" => "s"})
        assert %{"error" => %{"message" => message}} = receive_response(bridge, 2)
        assert message =~ "did not confirm the session start in time"

        # The session was closed, and the id can be used for a fresh start.
        send_request(bridge, 3, "session/prompt", %{
          "sessionId" => "s",
          "prompt" => [%{"type" => "text", "text" => "hi"}]
        })

        assert %{"error" => _} = receive_response(bridge, 3)
      after
        AdapterBridge.close(bridge)
      end
    end

    # The adapter's first write may find the process already gone. Either
    # way the client must get Claude Code's explanation.
    test "session/new reports why a CLI that exits without reading refused to start",
         %{root: root} do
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
      after
        AdapterBridge.close(bridge)
      end
    end

    defp bridge_history(root) do
      {:ok, state} = ClaudeSDK.init(cwd: root, claude_config_dir: Path.join(root, "config"))
      write_history(state, root)
    end

    test "session/fork succeeds once the CLI has confirmed the start", %{root: root} do
      bridge_history(root)
      bridge = start_bridge(root, ClaudeStart.write_cli(Path.join(root, "claude")))

      try do
        send_request(bridge, 2, "session/fork", %{"cwd" => root, "sessionId" => @uuid})

        assert %{"result" => %{"sessionId" => forked_id, "configOptions" => [_ | _]}} =
                 receive_response(bridge, 2)

        assert forked_id != @uuid
      after
        AdapterBridge.close(bridge)
      end
    end

    test "session/fork fails when the CLI skipped a settings file", %{root: root} do
      transcript = bridge_history(root)

      settings =
        ~s({"errors":[{"file":"/tmp/settings.json","path":"","message":"Invalid or malformed JSON"}]})

      bridge =
        start_bridge(root, ClaudeStart.write_cli(Path.join(root, "claude"), settings: settings))

      try do
        send_request(bridge, 2, "session/fork", %{"cwd" => root, "sessionId" => @uuid})
        assert %{"error" => error} = receive_response(bridge, 2)
        assert error["message"] =~ "/tmp/settings.json (Invalid or malformed JSON)"
        assert Path.wildcard(Path.join(Path.dirname(transcript), "*.jsonl")) == [transcript]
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
