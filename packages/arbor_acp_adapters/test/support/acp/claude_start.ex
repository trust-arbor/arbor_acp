defmodule Arbor.ACP.TestSupport.ClaudeStart do
  @moduledoc false

  # Managed Claude sessions hold the `session/new`, `session/load` and
  # `session/resume` reply until Claude Code has answered `initialize` and
  # `get_settings`. Tests drive a stand-in CLI that never answers, so these
  # helpers play its two control responses.

  alias Arbor.ACP.Adapters.ClaudeSDK
  alias Arbor.ACP.AdapterSupport.Subprocess

  @start_methods ~w(session/new session/load session/resume)

  @doc "Translates `msg` and, for a session start, confirms it and returns the held reply."
  def translate_outbound(msg, state) do
    msg |> ClaudeSDK.translate_outbound(state) |> confirm(msg)
  end

  @doc "Turns the pending result of a session start into the reply the client receives."
  def confirm({:ok, :pending, state}, %{"id" => id, "method" => method})
      when method in @start_methods do
    {reply, _updates, state} = confirm_request(state, id)
    {:reply, reply, state}
  end

  def confirm({:messages, messages, state} = result, %{"id" => id, "method" => method})
      when method in @start_methods do
    if requested?(state, id) do
      {reply, _updates, state} = confirm_request(state, id)
      {:messages_and_reply, messages, reply, state}
    else
      result
    end
  end

  def confirm(result, _msg), do: result

  @doc "Confirms every start that is still pending, such as a fork's. Returns the state."
  def confirm_all(state) do
    Enum.reduce(Map.keys(state.pending_starts), state, fn session_id, state ->
      {_messages, state} = answer(state, session_id)
      state
    end)
  end

  @doc "Feeds one line from the session's Claude process to the adapter."
  def frame(state, session_id, line) do
    handle = Map.fetch!(state.session_processes, session_id).handle
    line = if is_binary(line), do: line, else: Jason.encode!(line)

    ClaudeSDK.handle_adapter_message(
      {:arbor_rpc, Subprocess.identity(handle), {:frame, make_ref(), line}},
      state
    )
  end

  @doc "A `control_response` success frame for `request_id`."
  def control_success(request_id, response \\ %{}) do
    %{
      "type" => "control_response",
      "response" => %{"subtype" => "success", "request_id" => request_id, "response" => response}
    }
  end

  @doc """
  Writes a stand-in `claude` that answers every control request with success.

  `:prelude` is shell run before the read loop, and `:settings` is the JSON body
  it returns for `get_settings`.
  """
  def write_cli(path, opts \\ []) do
    settings = Keyword.get(opts, :settings, "{}")

    File.write!(path, """
    #!/bin/sh
    #{Keyword.get(opts, :prelude, ":")}
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
      case "$line" in
        *'"subtype":"get_settings"'*)
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\\n' "$id" '#{settings}' ;;
        *'"type":"control_request"'*)
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\\n' "$id" ;;
      esac
    done
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp requested?(state, id),
    do: Enum.any?(state.pending_starts, fn {_sid, start} -> match?(%{id: ^id}, start.request) end)

  defp confirm_request(state, id) do
    {session_id, _start} =
      Enum.find(state.pending_starts, fn {_sid, start} -> match?(%{id: ^id}, start.request) end)

    {messages, state} = answer(state, session_id)
    {[%{"result" => reply}], updates} = Enum.split_with(messages, &(&1["id"] == id))
    {reply, updates, state}
  end

  defp answer(state, session_id) do
    start = Map.fetch!(state.pending_starts, session_id)

    Enum.reduce([start.init_id, start.settings_id], {[], state}, fn request_id, {acc, state} ->
      case frame(state, session_id, control_success(request_id)) do
        {:messages, messages, state} -> {acc ++ messages, state}
        {:skip, state} -> {acc, state}
      end
    end)
  end
end
