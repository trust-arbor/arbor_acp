defmodule Arbor.ACP.Adapters.Pi.PromptFlow do
  @moduledoc false

  # Pure prompt scheduling for the Pi ACP adapter: what happens to the active
  # prompt and the queue behind it. Nothing here writes to the Port — the
  # planners hand the root adapter an NDJSON payload and the updated state,
  # and the root decides how to deliver it.

  alias Arbor.ACP.Adapters.Pi.PromptError
  alias Arbor.ACP.Adapters.Pi.RPC
  alias Arbor.ACP.AdapterEvents
  alias Arbor.RPC.JSONRPC, as: Envelope
  alias Arbor.ACP.Adapters.Internal.PromptQueue
  alias Arbor.ACP.Adapters.Internal.Maps

  @typedoc """
  The subset of the adapter struct the prompt-flow helpers read and update.
  """
  @type state :: %{
          required(:session_id) => String.t() | nil,
          required(:pending_prompt) => map() | nil,
          required(:prompt_queue) => term(),
          required(:text_acc) => [String.t()],
          required(:last_usage) => map(),
          required(:msg_counter) => integer(),
          optional(any()) => any()
        }

  @type queued :: %{acp_id: term(), message: String.t(), images: list(), params: map()}

  @doc """
  Queues a prompt behind the active one and returns the ACP notices that tell
  the client where it landed.
  """
  @spec enqueue(term(), String.t(), list(), map(), state()) :: {[map()], state()}
  def enqueue(acp_id, message, images, params, state) do
    queued = %{acp_id: acp_id, message: message, images: images, params: params}
    queue = PromptQueue.enqueue(state.prompt_queue, queued)

    session_id = state.session_id
    queue_depth = PromptQueue.len(queue)

    notice =
      AdapterEvents.agent_message_chunk(
        session_id,
        "Queued message (position #{queue_depth})."
      )

    {[notice, queue_info_update(session_id, queue_depth, true)], %{state | prompt_queue: queue}}
  end

  @doc """
  Makes a prompt the active one: returns the native `prompt` NDJSON line and
  the state that expects its response.
  """
  @spec start_plan(term(), String.t(), list(), map(), state()) :: {String.t(), state()}
  def start_plan(acp_id, message, images, params, state) do
    {msg_id, next_counter} = RPC.next_prompt_id(state.msg_counter)

    rpc_msg =
      msg_id
      |> RPC.request(RPC.method(:prompt), %{"message" => message})
      |> Maps.put_non_empty("images", images)
      |> Maps.put_present("streamingBehavior", params["streamingBehavior"])

    prompt = %{
      acp_id: acp_id,
      msg_id: msg_id,
      cancel_requested: false,
      model_started?: false,
      error: nil
    }

    # The prompt runs in the adapter's current session: the caller has
    # already refused a request that names another one.
    state = %{
      state
      | pending_prompt: prompt,
        text_acc: [],
        last_usage: %{},
        msg_counter: next_counter
    }

    {RPC.line(rpc_msg), state}
  end

  @doc """
  Pops the next queued prompt, if any, off the front of the queue.
  """
  @spec next_queued(state()) :: {:ok, queued(), state()} | :empty
  def next_queued(state) do
    case PromptQueue.pop(state.prompt_queue) do
      {:value, queued, rest} -> {:ok, queued, %{state | prompt_queue: rest}}
      :empty -> :empty
    end
  end

  @doc """
  The ACP notices emitted once a queued prompt has become the active one.
  Call after `start_plan/5` so the session id and depth are the current ones.
  """
  @spec queue_started_messages(state()) :: [map()]
  def queue_started_messages(state) do
    queue_depth = PromptQueue.len(state.prompt_queue)

    [
      AdapterEvents.agent_message_chunk(
        state.session_id,
        "Starting queued message. (#{queue_depth} remaining)"
      ),
      queue_info_update(state.session_id, queue_depth, true)
    ]
  end

  @doc """
  Drains the queue on cancellation, answering every queued prompt as cancelled.
  """
  @spec cancel_queued(state()) :: {[map()], state()}
  def cancel_queued(state) do
    {queued, queue} = PromptQueue.drain(state.prompt_queue)

    responses =
      Enum.map(queued, fn queued ->
        Envelope.response(queued.acp_id, %{"stopReason" => "cancelled"})
      end)

    {responses, %{state | prompt_queue: queue}}
  end

  @spec mark_cancel_requested(state()) :: state()
  def mark_cancel_requested(%{pending_prompt: nil} = state), do: state

  def mark_cancel_requested(state) do
    put_in(state.pending_prompt[:cancel_requested], true)
  end

  @spec queue_cleared_messages(state(), boolean()) :: [map()]
  def queue_cleared_messages(state, had_queued) do
    if had_queued do
      [
        AdapterEvents.agent_message_chunk(state.session_id, "Cleared queued prompts."),
        queue_info_update(state.session_id, 0, not is_nil(state.pending_prompt))
      ]
    else
      []
    end
  end

  @doc """
  Completes the active prompt when Pi settles, plus the state with the prompt
  cleared. A prompt the client cancelled answers `cancelled`; a turn that
  failed (see `assistant_message_end/2`, `retry_ended/2` and
  `compaction_ended/2`) answers with `error_response.(acp_id, error)`; any
  other turn answers `end_turn` with the accumulated text and usage.
  """
  @spec settle(state(), (term(), PromptError.t() -> map())) :: {map(), state()}
  def settle(state, error_response) do
    prompt = state.pending_prompt || %{}

    response =
      cond do
        prompt[:cancel_requested] -> settled_response(prompt[:acp_id], "cancelled", state)
        prompt[:error] -> error_response.(prompt.acp_id, prompt.error)
        true -> settled_response(prompt[:acp_id], "end_turn", state)
      end

    {response, %{state | pending_prompt: nil, text_acc: [], last_usage: %{}}}
  end

  defp settled_response(acp_id, stop_reason, state) do
    text = state.text_acc |> Enum.reverse() |> Enum.join("")

    Envelope.response(acp_id, %{
      "stopReason" => stop_reason,
      "usage" => state.last_usage,
      "_meta" => %{"ex_mcp" => %{"text" => text, "sessionId" => state.session_id || "default"}}
    })
  end

  @doc """
  Folds an assistant `message_end` into the active prompt's turn. A provider
  failure (`stopReason: "error"`) fails the turn with its `errorMessage`;
  a later message that ended normally clears that failure, because a retry
  recovered. An aborted message leaves the turn as it is.
  """
  @spec assistant_message_end(map(), state()) :: state()
  def assistant_message_end(%{"stopReason" => "error"} = message, state),
    do: put_turn_error(state, PromptError.from_reason(message["errorMessage"]))

  def assistant_message_end(%{"stopReason" => "aborted"}, state), do: state

  def assistant_message_end(%{"stopReason" => reason}, state)
      when is_binary(reason) and reason != "",
      do: put_turn_error(state, nil)

  def assistant_message_end(_message, state), do: state

  @doc """
  Folds Pi's `auto_retry_end` into the active prompt's turn: retries that
  gave up (`success: false`) fail it with `finalError`, or with the failure
  already recorded, and the number of retries Pi made.
  """
  @spec retry_ended(map(), state()) :: state()
  def retry_ended(%{"success" => false} = event, %{pending_prompt: %{} = prompt} = state) do
    error =
      case event["finalError"] do
        reason when is_binary(reason) ->
          if String.trim(reason) == "",
            do: prompt[:error] || PromptError.from_reason(nil),
            else: PromptError.from_reason(reason)

        _missing ->
          prompt[:error] || PromptError.from_reason(nil)
      end

    put_turn_error(state, PromptError.with_retries(error, event["attempt"]))
  end

  def retry_ended(_event, state), do: state

  @doc """
  Folds Pi's `compaction_end` into the active prompt's turn: an automatic
  compaction that was aborted or failed fails it. A manual compaction
  (`/compact`) is reported by the command's own reply.
  """
  @spec compaction_ended(map(), state()) :: state()
  def compaction_ended(%{"reason" => "manual"}, state), do: state

  def compaction_ended(%{"aborted" => true}, state),
    do: put_turn_error(state, PromptError.from_reason("Compaction was cancelled."))

  def compaction_ended(event, state) do
    if compaction_failed?(event),
      do: put_turn_error(state, PromptError.from_reason(event["errorMessage"])),
      else: state
  end

  @doc """
  True when a compaction event reports an aborted or failed compaction: as in
  pi-acp, `aborted: true`, any `errorMessage` string, or a `null` result.
  """
  @spec compaction_failed?(map()) :: boolean()
  def compaction_failed?(event) do
    event["aborted"] == true or is_binary(event["errorMessage"]) or
      (Map.has_key?(event, "result") and is_nil(event["result"]))
  end

  defp put_turn_error(%{pending_prompt: %{} = prompt} = state, error),
    do: %{state | pending_prompt: Map.put(prompt, :error, error)}

  defp put_turn_error(state, _error), do: state

  @doc """
  True when a failed native response belongs to the active prompt rather than
  to a tracked control group.
  """
  @spec response_error?(String.t(), map(), state()) :: boolean()
  def response_error?(id, %{"success" => false}, %{pending_prompt: %{msg_id: id}}), do: true
  def response_error?(_id, _event, _state), do: false

  @doc """
  Records Pi's `agent_start` on the turn it belongs to: the active prompt, or
  the aborted turn whose prompt was already answered.
  """
  @spec mark_model_started(state()) :: state()
  def mark_model_started(%{pending_prompt: %{} = prompt} = state),
    do: %{state | pending_prompt: Map.put(prompt, :model_started?, true)}

  def mark_model_started(%{aborted_turn: %{} = turn} = state),
    do: %{state | aborted_turn: Map.put(turn, :model_started?, true)}

  def mark_model_started(state), do: state

  @doc """
  True when `event` is Pi's reply to `turn`'s prompt (the active prompt or an
  aborted turn) saying that the input was handled without a model run.

  Pi 1.x replies to `prompt` with `data.disposition`: `"started"`, `"queued"`
  or `"handled"`. An extension command, or an `input` handler that returns
  `handled`, consumes the input; Pi then emits no `agent_start` and no
  `agent_settled`, so the reply is the only sign that the turn is over. An
  extension can also start a run itself and not wait for it, and that run's
  `agent_start` can follow the reply: the adapter ends the turn only when
  the reply to a `get_state` sent after it comes with no `agent_start`
  before it (`handled_confirmed?/2`). A run whose `agent_start` came first
  settles on `agent_settled`.
  """
  @spec handled_without_run?(String.t(), map(), map() | nil) :: boolean()
  def handled_without_run?(
        id,
        %{"success" => true, "data" => %{"disposition" => "handled"}},
        %{msg_id: id} = turn
      ),
      do: not Map.get(turn, :model_started?, false)

  def handled_without_run?(_id, _event, _turn), do: false

  @doc """
  True when `id` answers the `get_state` sent after `turn`'s handled reply,
  and no `agent_start` came in between: Pi ran no model for the input, and
  the turn is over.
  """
  @spec handled_confirmed?(term(), map() | nil) :: boolean()
  def handled_confirmed?(id, %{handled_probe: id} = turn) when not is_nil(id),
    do: not Map.get(turn, :model_started?, false)

  def handled_confirmed?(_id, _turn), do: false

  defp queue_info_update(session_id, queue_depth, running?) do
    AdapterEvents.session_info_update(session_id, %{
      "_meta" => %{
        "ex_mcp" => %{"pi" => %{"queueDepth" => queue_depth, "running" => running?}}
      }
    })
  end
end
