defmodule Arbor.ACP.Adapters.ClaudeSDK.FaultsGoldenTest do
  @moduledoc """
  Characterization gate for the Claude SDK adapter's fault handling
  (`docs/POST_1_0_MAINTENANCE_PLAN.md`, "Claude adapter characterization
  gate": cancellation, `interrupt`, error replies, late and unknown
  responses, and subprocess exit).

  Each test drives `Arbor.ACP.Adapters.ClaudeSDK` through
  `Arbor.ACP.Test.ClaudeGolden` and compares the recorded transcript against a
  committed fixture under `test/fixtures/acp/claude/faults/`. The fixtures
  pin:

    * `session/cancel` writing a plain SDK `interrupt` control request
      (without `cancel_queued`, so Claude Code keeps what waits in its
      queue), preceded for a pending prompt by a `cancel_async_message` for
      that prompt's `uuid`, and answering every queued prompt of that
      session with `stopReason: "cancelled"` while leaving the *active*
      prompt pending until Claude Code's own `result` for the interrupted
      turn, which answers it `cancelled` with that result's usage and
      `_meta` (the CLI reports an interrupt as `error_during_execution`
      with a null or `tool_use` stop reason, never `cancelled`); a prompt
      held for its background subagents answered at once from the result it
      holds, after which the aborted result of a turn Claude Code started
      since does not answer the next prompt, and nothing is owed when no
      such turn runs; a cancelled prompt not waiting for subagents; the
      next prompt keeping its own stop reason; and a cancel that names
      another session, one that names none, and one with nothing open at
      all;
    * a `cancel_async_message` reply or interrupt receipt that does not
      withdraw the running prompt (`cancelled: false`, an error from a CLI
      without the request, a receipt that does not list it) leaving it to
      its own result;
    * a cancel while the prompt waits in Claude Code's queue behind a turn
      Claude Code started on its own: the `cancel_async_message` reply
      `cancelled: true` answers it `cancelled` at once and starts the next
      queued prompt, which the stopped turn's aborted result (even one
      without an `origin`) does not answer; a prompt that the request did
      not withdraw (a CLI without it, or `cancelled: false`) and that the
      interrupt receipt lists under `still_queued` waiting for its own
      result, which the stopped turn's result does not answer even without
      an `origin`; a stopped turn's result that comes before the reply,
      after which the next prompt's own aborted result still answers it;
      a stopped turn's result that pays one cancel's debt not counting as
      the turn a later cancel stopped; and a reply or receipt that comes
      after its prompt was answered (by its result, or by a `session/close`
      before a prompt reuses its id) answering no prompt, while the turn the
      interrupt stopped is still owed; and that debt outliving a
      `session/close`, since the unmanaged Claude Code still ends the turn;
    * the prompt queue: a second prompt being skipped rather than written,
      draining in order on each `result`, and being cancelled wholesale by
      `session/cancel`, `session/close` and `session/delete`;
    * the `read_file` control request round trip (`fs/read_text_file`, the
      `contents` / `content` reply spellings, the `absPath` fallback) and
      the control error a client error reply writes;
    * a `read_file` response at its exact `max_bytes` boundary succeeding
      without inventing an ACP byte-limit field; focused public-callback
      tests in `file_read_limit_test.exs` cover refusals, UTF-8 byte counts,
      cancellation and one-time settlement;
    * the fail-closed answers for control requests the adapter does not
      implement and for a malformed control request;
    * `control_cancel_request` dropping a pending client request so a late
      reply writes nothing, a duplicate reply being dropped the same way,
      a reply for an id that was never issued, and a response that is
      neither a result nor an error;
    * the outbound messages that are skipped without a write: an unknown
      method, an unknown notification, and a message with neither a method
      nor an id; and the inbound lines that are skipped: a blank line,
      whitespace, non-JSON, a JSON array, and an unknown event type.

  Subprocess exit is deliberately absent. These goldens pass `managed: false`,
  so they stay on the single-process translation path and do not open a
  Claude process. Port exit, port close and partial-line buffering of a
  managed session process are covered by the adapter's isolation tests and
  by `Arbor.ACP.AdapterBridge`.

  Mutation check (2026-09-21): in `claude_sdk.ex`, making
  `handle_notification("session/cancel", ...)` skip the queue sweep
  (returning `{:ok, data, state}` without calling `cancel_queued_prompts/2`)
  fails `cancel_answers_every_queued_prompt`.

  Mutation check (2026-12-08): in `claude_sdk/mapper.ex`, answering with
  `stop_reason(result)` whatever the cancel (dropping the
  `cancel_requested?/1` branch of `settle_result/2`) fails every
  `cancellation` test that settles an interrupted prompt and
  `a_queued_prompt_for_another_session_is_kept_by_a_scoped_cancel`.

  Mutation check (2026-12-08): in `claude_sdk/mapper.ex`, ignoring a
  `cancel_async_message` reply of `cancelled: true` (`withdraw_reply/5`
  changing nothing) fails
  `cancel_answers_a_prompt_claude_code_withdrew_from_its_queue`,
  `the_stopped_turns_result_does_not_answer_the_next_prompt` and
  `a_stopped_turns_result_before_the_reply_is_not_owed_again`; dropping the
  owed interrupted result (`owed_interrupted_result?/2` always false) fails
  `the_stopped_turns_result_does_not_answer_the_next_prompt`,
  `a_still_queued_prompt_is_not_answered_by_a_stopped_turn_without_origin`
  and `the_stopped_turn_after_a_held_prompt_does_not_answer_the_next_prompt`.
  In `claude_sdk.ex`, an `interrupt` with `cancel_queued: true` fails every
  test that cancels, and leaving out the `cancel_async_message` before the
  interrupt fails every test that cancels a prompt written to Claude Code.

  Mutation check (2026-12-08, agy r3 finding 3): in `claude_sdk/mapper.ex`,
  letting `handle_result/2` run `note_stopped_result/2` on a result that
  `owed_interrupted_result?/2` claimed fails
  `a_result_that_pays_one_cancel_is_not_the_next_cancels_stopped_turn`.

  Mutation check (2026-12-08, agy r3 finding 4 and Grok r3 Medium 2): in
  `claude_sdk.ex`, owing a result whenever a held prompt is cancelled
  (`cancel_pending_prompt/2` ignoring `turn_active?`) fails
  `an_idle_cancel_of_a_held_prompt_owes_no_result`.

  Mutation check (2026-12-08, agy r3 finding 5): in `claude_sdk/mapper.ex`,
  answering a `cancelled: true` reply's prompt by its JSON-RPC id alone
  fails `a_reply_for_a_closed_prompt_does_not_answer_its_reused_id`;
  owing the stopped turn only while the reply's or receipt's prompt is
  still pending fails it and
  `a_receipt_after_its_prompt_closed_still_owes_the_stopped_turn`.

  Mutation check (2026-12-08, Grok r3 Medium 1): in `claude_sdk.ex`,
  clearing `interrupted_result_owed?` when an unmanaged session closes
  fails `a_cancel_debt_outlives_an_unmanaged_session_close`. Clearing it
  when a managed session's process is replaced is pinned by
  `managed_session_lifecycle_test.exs`.

  To regenerate a fixture after an intentional behavior change, run the test
  with `CLAUDE_GOLDEN=update mix test <this file>[:line]`; that run rewrites
  the fixture and fails on purpose, so review the diff and re-run without
  the variable to confirm.
  """

  use ExUnit.Case, async: true

  alias Arbor.ACP.Test.ClaudeGolden
  alias Arbor.ACP.Test.ClaudeGolden.Flows

  @area "faults"

  describe "cancellation" do
    test "cancel_writes_the_interrupt_control_request" do
      steps = turn() ++ [Flows.cancel()]

      transcript =
        ClaudeGolden.assert_golden(@area, "cancel_writes_the_interrupt_control_request", steps)

      assert %{tag: :ok, writes: [withdraw, interrupt]} = ClaudeGolden.last_result(transcript)
      assert [uuid] = Flows.prompt_uuids(transcript)

      assert %{"subtype" => "cancel_async_message", "message_uuid" => ^uuid} =
               withdraw["request"]

      assert interrupt["request"] == %{"subtype" => "interrupt"}
    end

    test "cancel_answers_every_queued_prompt" do
      steps =
        turn() ++
          [
            Flows.prompt("acp-prompt-2", "second"),
            Flows.prompt("acp-prompt-3", "third"),
            Flows.cancel()
          ]

      transcript = ClaudeGolden.assert_golden(@area, "cancel_answers_every_queued_prompt", steps)

      assert %{tag: :messages_and_write, messages: messages} =
               ClaudeGolden.last_result(transcript)

      assert Enum.map(messages, & &1["id"]) == ["acp-prompt-2", "acp-prompt-3"]
      assert Enum.all?(messages, &(&1["result"]["stopReason"] == "cancelled"))
    end

    test "cancel_answers_the_interrupted_prompt_cancelled" do
      steps =
        turn() ++
          [
            Flows.cancel(),
            {:note,
             "Claude Code answers the interrupt with an ordinary result: no stop reason, " <>
               "is_error, aborted_streaming. The prompt still ends cancelled."},
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "cancel_answers_the_interrupted_prompt_cancelled",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => result}] = prompt_responses(transcript)
      assert result["stopReason"] == "cancelled"
      assert result["usage"]["inputTokens"] == 12

      assert result["_meta"]["ex_mcp"]["claude_sdk"]["resultSubtype"] ==
               "error_during_execution"
    end

    test "cancel_during_a_tool_round_answers_cancelled" do
      steps =
        turn() ++
          [
            Flows.cancel(),
            {:note,
             "An interrupt during a tool round leaves the last API stop reason, tool_use, " <>
               "on the result"},
            Flows.result(
              interrupted_result(%{
                "stop_reason" => "tool_use",
                "terminal_reason" => "aborted_tools"
              })
            )
          ]

      transcript =
        ClaudeGolden.assert_golden(@area, "cancel_during_a_tool_round_answers_cancelled", steps)

      assert [%{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}}] =
               prompt_responses(transcript)
    end

    test "a_cancelled_prompt_does_not_wait_for_background_subagents" do
      steps =
        turn() ++
          [
            Flows.cancel(),
            Flows.system("task_started", %{
              "task_id" => "task-1",
              "subagent_type" => "explorer",
              "description" => "Explore"
            }),
            {:note, "The interrupted result answers the prompt at once"},
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_cancelled_prompt_does_not_wait_for_background_subagents",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}}] =
               prompt_responses(transcript)
    end

    test "the_prompt_after_a_cancelled_one_keeps_its_own_stop_reason" do
      steps =
        turn() ++
          [
            Flows.cancel(),
            Flows.prompt("acp-prompt-2", "second"),
            {:note, "The interrupted result answers the first prompt and starts the second"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.result(%{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "the_prompt_after_a_cancelled_one_keeps_its_own_stop_reason",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => %{"stopReason" => "end_turn"}}
             ] = prompt_responses(transcript)
    end

    test "cancel_without_a_session_id_uses_the_active_prompt_session" do
      steps = turn() ++ [Flows.cancel(%{})]

      ClaudeGolden.assert_golden(
        @area,
        "cancel_without_a_session_id_uses_the_active_prompt_session",
        steps
      )
    end

    test "cancel_for_another_session_keeps_the_queue" do
      steps =
        turn() ++
          [
            Flows.prompt("acp-prompt-2", "second"),
            Flows.cancel(%{"sessionId" => "other-session"}),
            {:note, "The queued prompt survived and still drains on the next result"},
            Flows.result()
          ]

      ClaudeGolden.assert_golden(@area, "cancel_for_another_session_keeps_the_queue", steps)
    end

    test "cancel_without_any_session_still_interrupts" do
      steps = [Flows.cancel(%{})]

      transcript =
        ClaudeGolden.assert_golden(@area, "cancel_without_any_session_still_interrupts", steps)

      assert %{tag: :ok, writes: [%{"request" => %{"subtype" => "interrupt"} = request}]} =
               ClaudeGolden.last_result(transcript)

      refute Map.has_key?(request, "cancel_queued")
    end

    test "the_stopped_turn_after_a_held_prompt_does_not_answer_the_next_prompt" do
      steps =
        turn() ++
          [
            Flows.system("task_started", %{
              "task_id" => "task-1",
              "subagent_type" => "explorer",
              "description" => "Explore"
            }),
            Flows.result(%{"stop_reason" => "end_turn", "result" => "held answer"}),
            {:note, "Claude Code starts a turn of its own while the prompt waits"},
            Flows.text_delta("The explorer reported. "),
            Flows.cancel(),
            Flows.prompt("acp-prompt-2", "second"),
            {:note,
             "The interrupt stopped a turn Claude Code started on its own after the held " <>
               "result; its aborted result has no origin and ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.text_delta("Second."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "the_stopped_turn_after_a_held_prompt_does_not_answer_the_next_prompt",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => second}
             ] = prompt_responses(transcript)

      assert second["stopReason"] == "end_turn"
      assert get_in(second, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Second."
    end

    test "an_idle_cancel_of_a_held_prompt_owes_no_result" do
      steps =
        turn() ++
          [
            Flows.system("task_started", %{
              "task_id" => "task-1",
              "subagent_type" => "explorer",
              "description" => "Explore"
            }),
            Flows.result(%{"stop_reason" => "end_turn", "result" => "held answer"}),
            {:note,
             "Claude Code runs no turn: the interrupt stops nothing, and no result " <>
               "is owed"},
            Flows.cancel(),
            Flows.prompt("acp-prompt-2", "second"),
            Flows.text_delta("Second."),
            Flows.cancel(),
            {:note,
             "An aborted result that names no prompt (an older CLI) is the second " <>
               "prompt's own"},
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "an_idle_cancel_of_a_held_prompt_owes_no_result",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => second}
             ] = prompt_responses(transcript)

      assert second["stopReason"] == "cancelled"
      assert get_in(second, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Second."
    end

    test "cancel_answers_a_held_prompt_from_its_deferred_result" do
      steps =
        turn() ++
          [
            Flows.system("task_started", %{
              "task_id" => "task-1",
              "subagent_type" => "explorer",
              "description" => "Explore"
            }),
            Flows.result(%{"stop_reason" => "end_turn", "result" => "held answer"}),
            {:note,
             "The prompt waits for its subagent; the cancel answers it now, cancelled, " <>
               "from the result it holds"},
            Flows.cancel(),
            {:note, "A later result has no prompt to answer"},
            Flows.result()
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "cancel_answers_a_held_prompt_from_its_deferred_result",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => result}] = prompt_responses(transcript)
      assert result["stopReason"] == "cancelled"
      assert result["usage"]["outputTokens"] == 7
      assert result["_meta"]["ex_mcp"]["claude_sdk"]["text"] == "held answer"

      assert %{tag: :messages_and_write, writes: [%{"request" => %{"subtype" => "interrupt"}}]} =
               transcript |> Enum.at(-3) |> Map.fetch!(:result)
    end

    test "the_interrupt_response_is_consumed_silently" do
      steps = turn() ++ [Flows.cancel(), {:respond_control, "interrupt", %{}}]

      transcript =
        ClaudeGolden.assert_golden(@area, "the_interrupt_response_is_consumed_silently", steps)

      assert %{tag: :skip} = ClaudeGolden.last_result(transcript)
    end

    test "a_control_error_response_is_consumed_silently" do
      steps =
        turn() ++ [Flows.cancel(), {:respond_control_error, "interrupt", "no turn in flight"}]

      ClaudeGolden.assert_golden(@area, "a_control_error_response_is_consumed_silently", steps)
    end

    test "a_receipt_that_does_not_name_the_running_prompt_leaves_it_to_its_result" do
      steps =
        turn() ++
          [
            Flows.cancel(),
            {:respond_control, "cancel_async_message", %{"cancelled" => false}},
            {:respond_control, "interrupt", %{"still_queued" => []}},
            Flows.result_naming_prompt(-1, interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_receipt_that_does_not_name_the_running_prompt_leaves_it_to_its_result",
          steps
        )

      assert [%{"result" => %{"stopReason" => "cancelled", "usage" => %{"inputTokens" => 12}}}] =
               prompt_responses(transcript)
    end

    test "a_cli_without_cancel_async_message_leaves_the_prompt_to_its_result" do
      steps =
        turn() ++
          [
            Flows.cancel(),
            {:note, "A Claude Code without cancel_async_message rejects it"},
            {:respond_control_error, "cancel_async_message",
             "Unsupported control request subtype: cancel_async_message"},
            {:respond_control, "interrupt", %{}},
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_cli_without_cancel_async_message_leaves_the_prompt_to_its_result",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}}] =
               prompt_responses(transcript)
    end
  end

  # A prompt the client sends while a turn that Claude Code started on its own
  # runs waits in Claude Code's queue, and Claude Code runs it after that turn
  # (claude-agent-acp 1762ccf). `session/cancel` withdraws the prompt from
  # that queue with `cancel_async_message` and interrupts the autonomous turn.
  describe "cancel while the prompt waits behind an autonomous turn" do
    test "cancel_answers_a_prompt_claude_code_withdrew_from_its_queue" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note, "Claude Code withdraws the waiting prompt: it will not run"},
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            {:note, "The plain interrupt keeps what else waits in Claude Code's queue"},
            {:respond_control, "interrupt", %{"still_queued" => []}},
            {:note, "The stopped turn's own result follows the replies"},
            Flows.result(
              interrupted_result(%{
                "stop_reason" => nil,
                "origin" => %{"kind" => "task-notification"}
              })
            )
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "cancel_answers_a_prompt_claude_code_withdrew_from_its_queue",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"} = result}] =
               prompt_responses(transcript)

      refute Map.has_key?(result, "usage")

      assert %{tag: :messages, messages: [%{"id" => "acp-prompt"}]} =
               transcript |> Enum.at(-5) |> Map.fetch!(:result)

      assert %{writes: [withdraw, interrupt]} =
               transcript |> Enum.at(-7) |> Map.fetch!(:result)

      assert %{"subtype" => "cancel_async_message", "message_uuid" => "<prompt-uuid-1>"} =
               withdraw["request"]

      assert interrupt["request"] == %{"subtype" => "interrupt"}
    end

    test "cancel_keeps_a_prompt_claude_code_still_runs_until_its_result" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note,
             "A CLI without cancel_async_message keeps the prompt queued: it still runs, " <>
               "so it is not answered yet"},
            {:respond_control_error, "cancel_async_message",
             "Unsupported control request subtype: cancel_async_message"},
            {:respond_control, "interrupt",
             fn transcript -> %{"still_queued" => Flows.prompt_uuids(transcript)} end},
            Flows.result(
              interrupted_result(%{
                "stop_reason" => nil,
                "origin" => %{"kind" => "task-notification"}
              })
            ),
            {:note, "Claude Code runs the prompt and names it in its result"},
            Flows.text_delta("Hello."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "cancel_keeps_a_prompt_claude_code_still_runs_until_its_result",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => result}] = prompt_responses(transcript)
      assert result["stopReason"] == "cancelled"
      assert result["usage"]["inputTokens"] == 12
      assert get_in(result, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Hello."
      assert List.last(ClaudeGolden.messages(transcript))["id"] == "acp-prompt"
    end

    test "a_still_queued_prompt_is_not_answered_by_a_stopped_turn_without_origin" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note,
             "The prompt was just then being taken into the queue: Claude Code did not " <>
               "withdraw it, and the interrupt leaves it queued"},
            {:respond_control, "cancel_async_message", %{"cancelled" => false}},
            {:respond_control, "interrupt",
             fn transcript -> %{"still_queued" => Flows.prompt_uuids(transcript)} end},
            {:note,
             "The stopped turn has no origin (a scheduler fire): the receipt says it " <>
               "was not the prompt's, so it ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            {:note, "Claude Code runs the prompt and names it in its result"},
            Flows.text_delta("Hello."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_still_queued_prompt_is_not_answered_by_a_stopped_turn_without_origin",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => result}] = prompt_responses(transcript)
      assert result["stopReason"] == "cancelled"
      assert get_in(result, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Hello."
      assert List.last(ClaudeGolden.messages(transcript))["id"] == "acp-prompt"
    end

    test "a_stopped_turns_result_before_the_reply_is_not_owed_again" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            Flows.prompt("acp-prompt-2", "second"),
            {:note, "The stopped turn's result comes in before the cancel_async_message reply"},
            Flows.result(
              interrupted_result(%{
                "stop_reason" => nil,
                "origin" => %{"kind" => "task-notification"}
              })
            ),
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            {:note,
             "The reply answers the first prompt and starts the second, which is " <>
               "cancelled in turn: its aborted result names no prompt, and answers it"},
            Flows.cancel(),
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_stopped_turns_result_before_the_reply_is_not_owed_again",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => %{"stopReason" => "cancelled"}}
             ] = prompt_responses(transcript)
    end

    test "the_stopped_turns_result_does_not_answer_the_next_prompt" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            Flows.prompt("acp-prompt-2", "second"),
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            {:note,
             "The reply answers the first prompt and starts the second. The stopped " <>
               "turn's result has no origin (a scheduler fire) and still ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "the_stopped_turns_result_does_not_answer_the_next_prompt",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => %{"stopReason" => "end_turn"}}
             ] = prompt_responses(transcript)

      assert ["<prompt-uuid-1>", "<prompt-uuid-2>"] = Flows.prompt_uuids(transcript)
    end

    test "a_result_that_pays_one_cancel_is_not_the_next_cancels_stopped_turn" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            Flows.prompt("acp-prompt-2", "second"),
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            {:note,
             "The first prompt is withdrawn and the second starts; it waits behind the " <>
               "stopped turn, and is cancelled too"},
            Flows.cancel(),
            {:note,
             "The first cancel's stopped turn ends. Its aborted result pays that " <>
               "cancel's debt and says nothing about the second cancel"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            {:note,
             "Claude Code starts another turn of its own (a scheduler fire) ahead of " <>
               "the second prompt; the second interrupt stops it"},
            Flows.text_delta("Another task finished. "),
            Flows.prompt("acp-prompt-3", "third"),
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            {:note, "That turn's aborted result has no origin either and ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.text_delta("Third."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_result_that_pays_one_cancel_is_not_the_next_cancels_stopped_turn",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-3", "result" => third}
             ] = prompt_responses(transcript)

      assert third["stopReason"] == "end_turn"
      assert get_in(third, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Third."
    end

    test "a_reply_for_a_closed_prompt_does_not_answer_its_reused_id" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note, "The session closes before Claude Code replies; the prompt is answered"},
            Flows.session_close("acp-close"),
            Flows.session_new("acp-new-2"),
            {:note, "The client reuses the closed prompt's JSON-RPC id"},
            Flows.prompt("acp-prompt", "again"),
            {:note,
             "Claude Code withdrew the closed prompt, not this one: the new prompt " <>
               "still runs, after the stopped turn"},
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            {:note, "The stopped turn has no origin and ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.text_delta("Again."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_reply_for_a_closed_prompt_does_not_answer_its_reused_id",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt", "result" => again}
             ] = prompt_responses(transcript)

      assert again["stopReason"] == "end_turn"
      assert get_in(again, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Again."
    end

    test "a_receipt_after_its_prompt_closed_still_owes_the_stopped_turn" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:respond_control_error, "cancel_async_message",
             "Unsupported control request subtype: cancel_async_message"},
            Flows.session_close("acp-close"),
            Flows.session_new("acp-new-2"),
            Flows.prompt("acp-prompt-2", "second"),
            {:note,
             "The receipt still lists the closed prompt: the turn the interrupt stopped " <>
               "was not the new prompt's"},
            {:respond_control, "interrupt",
             fn transcript -> %{"still_queued" => [hd(Flows.prompt_uuids(transcript))]} end},
            {:note, "The stopped turn has no origin and ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.text_delta("Second."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_receipt_after_its_prompt_closed_still_owes_the_stopped_turn",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => second}
             ] = prompt_responses(transcript)

      assert second["stopReason"] == "end_turn"
      assert get_in(second, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Second."
    end

    test "a_cancel_debt_outlives_an_unmanaged_session_close" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            {:note,
             "The session closes before the stopped turn ends; Claude Code still runs " <>
               "and still ends that turn"},
            Flows.session_close("acp-close"),
            Flows.session_new("acp-new-2"),
            Flows.prompt("acp-prompt-2", "second"),
            {:note, "The stopped turn has no origin and ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.text_delta("Second."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_cancel_debt_outlives_an_unmanaged_session_close",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => second}
             ] = prompt_responses(transcript)

      assert second["stopReason"] == "end_turn"
      assert get_in(second, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Second."
    end

    test "a_turn_is_running_from_its_init" do
      steps =
        turn() ++
          [
            Flows.system("task_started", %{
              "task_id" => "task-1",
              "subagent_type" => "explorer",
              "description" => "Explore"
            }),
            Flows.result(%{"stop_reason" => "end_turn", "result" => "held answer"}),
            {:note,
             "Claude Code starts a turn of its own while the prompt waits, and has " <>
               "streamed nothing yet"},
            Flows.system_init(),
            Flows.cancel(),
            Flows.prompt("acp-prompt-2", "second"),
            {:note, "The interrupt stopped that turn; its aborted result ends it only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.text_delta("Second."),
            Flows.result_naming_prompt(-1, %{"stop_reason" => "end_turn"})
          ]

      transcript = ClaudeGolden.assert_golden(@area, "a_turn_is_running_from_its_init", steps)

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => second}
             ] = prompt_responses(transcript)

      assert get_in(second, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Second."
    end

    test "a_replayed_transcript_is_no_running_turn" do
      session = Flows.session_uuid(1)

      history =
        Flows.session_jsonl(session, [
          %{
            "type" => "user",
            "uuid" => "user-1",
            "cwd" => Flows.cwd(),
            "timestamp" => "2026-01-01T00:00:00Z",
            "message" => %{"role" => "user", "content" => "hello"}
          },
          %{
            "type" => "assistant",
            "uuid" => "assistant-1",
            "timestamp" => "2026-01-01T00:00:01Z",
            "message" => %{
              "role" => "assistant",
              "content" => [%{"type" => "text", "text" => "hi there"}]
            }
          }
        ])

      steps = [
        history,
        Flows.session_load("acp-load", session),
        Flows.prompt("acp-prompt", "first"),
        Flows.system("task_started", %{
          "task_id" => "task-1",
          "subagent_type" => "explorer",
          "description" => "Explore"
        }),
        Flows.result(%{"stop_reason" => "end_turn", "result" => "held answer"}),
        {:note, "The session is loaded again while the prompt waits; Claude Code is idle"},
        Flows.session_load("acp-load-2", session),
        {:note, "The replayed history runs no turn, so the interrupt stops nothing"},
        Flows.cancel(),
        Flows.prompt("acp-prompt-2", "second"),
        Flows.text_delta("Second."),
        Flows.cancel(),
        {:note,
         "An aborted result that names no prompt (an older CLI) is the second " <>
           "prompt's own"},
        Flows.result(interrupted_result(%{"stop_reason" => nil}))
      ]

      transcript =
        ClaudeGolden.assert_golden(@area, "a_replayed_transcript_is_no_running_turn", steps)

      assert [
               %{"id" => "acp-prompt", "result" => first},
               %{"id" => "acp-prompt-2", "result" => %{"stopReason" => "cancelled"}}
             ] = prompt_responses(transcript)

      assert first["stopReason"] == "cancelled"

      assert get_in(first, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "held answer",
             "the replayed history must not add to the held prompt's text"
    end

    test "an_idle_withdrawal_owes_no_result" do
      steps =
        turn() ++
          [
            {:note,
             "Claude Code is idle and has not yet taken the prompt for a turn: it " <>
               "withdraws the prompt, and the interrupt stops nothing"},
            Flows.cancel(),
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            Flows.prompt("acp-prompt-2", "second"),
            Flows.text_delta("Second."),
            Flows.cancel(),
            {:note,
             "An aborted result that names no prompt (an older CLI) is the second " <>
               "prompt's own"},
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript = ClaudeGolden.assert_golden(@area, "an_idle_withdrawal_owes_no_result", steps)

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => %{"stopReason" => "cancelled"}}
             ] = prompt_responses(transcript)
    end

    test "a_late_withdrawal_after_the_prompts_own_result_owes_nothing" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note, "The prompt was running: its own aborted result answers it"},
            Flows.result_naming_prompt(-1, interrupted_result(%{"stop_reason" => nil})),
            Flows.prompt("acp-prompt-2", "second"),
            Flows.text_delta("Second."),
            {:note, "A reply that contradicts that result owes no other turn"},
            {:respond_control, "cancel_async_message", %{"cancelled" => true}},
            Flows.cancel(),
            {:note,
             "An aborted result that names no prompt (an older CLI) is the second " <>
               "prompt's own"},
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_late_withdrawal_after_the_prompts_own_result_owes_nothing",
          steps
        )

      assert [
               %{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}},
               %{"id" => "acp-prompt-2", "result" => %{"stopReason" => "cancelled"}}
             ] = prompt_responses(transcript)
    end

    test "a_repeated_cancel_adds_no_interrupt" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note,
             "Cancelled again before Claude Code answers the first cancel: nothing " <>
               "more is written"},
            Flows.cancel(),
            {:respond_control, "cancel_async_message", %{"cancelled" => false}},
            {:respond_control, "interrupt",
             fn transcript -> %{"still_queued" => Flows.prompt_uuids(transcript)} end},
            {:note, "The stopped turn has no origin and ends that turn only"},
            Flows.result(interrupted_result(%{"stop_reason" => nil})),
            Flows.text_delta("Hello."),
            Flows.cancel(),
            {:note,
             "The prompt runs and is cancelled again; its aborted result names no " <>
               "prompt (an older CLI) and answers it"},
            Flows.result(interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript = ClaudeGolden.assert_golden(@area, "a_repeated_cancel_adds_no_interrupt", steps)

      assert [%{"id" => "acp-prompt", "result" => result}] = prompt_responses(transcript)
      assert result["stopReason"] == "cancelled"
      assert get_in(result, ["_meta", "ex_mcp", "claude_sdk", "text"]) == "Hello."

      interrupts =
        transcript
        |> ClaudeGolden.writes()
        |> Enum.count(&match?(%{"request" => %{"subtype" => "interrupt"}}, &1))

      assert interrupts == 2
    end

    test "a_repeated_cancel_answers_a_queued_prompt_without_a_write" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note, "A second prompt waits in the adapter behind the first"},
            Flows.prompt("acp-prompt-2", "second"),
            {:note,
             "Cancelled again before Claude Code answers: the waiting prompt is " <>
               "answered, and nothing is written"},
            Flows.cancel()
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_repeated_cancel_answers_a_queued_prompt_without_a_write",
          steps
        )

      assert %{tag: :messages, messages: [%{"id" => "acp-prompt-2", "result" => result}]} =
               ClaudeGolden.last_result(transcript)

      assert result["stopReason"] == "cancelled"
    end

    test "a_cancel_after_the_stopped_turn_ended_interrupts_the_prompt" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            {:note, "Claude Code did not withdraw the prompt"},
            {:respond_control, "cancel_async_message", %{"cancelled" => false}},
            {:note,
             "The stopped turn ends before the interrupt's reply is read, and Claude " <>
               "Code starts the prompt"},
            Flows.result(
              interrupted_result(%{
                "stop_reason" => nil,
                "origin" => %{"kind" => "task-notification"}
              })
            ),
            Flows.text_delta("Hello."),
            {:note, "A cancel now must interrupt the prompt's own turn"},
            Flows.cancel(),
            Flows.result_naming_prompt(-1, interrupted_result(%{"stop_reason" => nil}))
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_cancel_after_the_stopped_turn_ended_interrupts_the_prompt",
          steps
        )

      assert [%{"id" => "acp-prompt", "result" => %{"stopReason" => "cancelled"}}] =
               prompt_responses(transcript)

      interrupts =
        transcript
        |> ClaudeGolden.writes()
        |> Enum.count(&match?(%{"request" => %{"subtype" => "interrupt"}}, &1))

      assert interrupts == 2
    end

    test "a_late_reply_does_not_answer_a_settled_prompt" do
      steps =
        autonomous_turn_then_prompt() ++
          [
            Flows.cancel(),
            Flows.result_naming_prompt(-1, interrupted_result(%{"stop_reason" => nil})),
            Flows.prompt("acp-prompt-2", "second"),
            {:note, "The first prompt is answered; a reply for it changes nothing"},
            {:respond_control, "cancel_async_message", %{"cancelled" => true}}
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_late_reply_does_not_answer_a_settled_prompt",
          steps
        )

      assert [%{"id" => "acp-prompt"}] = prompt_responses(transcript)
      assert %{tag: :skip} = ClaudeGolden.last_result(transcript)
    end
  end

  describe "prompt queue" do
    test "a_second_prompt_is_queued_rather_than_written" do
      steps = turn() ++ [Flows.prompt("acp-prompt-2", "second")]

      transcript =
        ClaudeGolden.assert_golden(@area, "a_second_prompt_is_queued_rather_than_written", steps)

      assert %{tag: :ok, skipped: true} = ClaudeGolden.last_result(transcript)
    end

    test "queued_prompts_drain_in_order" do
      steps =
        turn() ++
          [
            Flows.prompt("acp-prompt-2", "second"),
            Flows.prompt("acp-prompt-3", "third"),
            Flows.result(),
            Flows.result(),
            Flows.result()
          ]

      transcript = ClaudeGolden.assert_golden(@area, "queued_prompts_drain_in_order", steps)

      assert Enum.map(prompt_responses(transcript), & &1["id"]) == [
               "acp-prompt",
               "acp-prompt-2",
               "acp-prompt-3"
             ]
    end

    test "session_close_cancels_the_queue" do
      steps =
        turn() ++ [Flows.prompt("acp-prompt-2", "second"), Flows.session_close("acp-close")]

      transcript = ClaudeGolden.assert_golden(@area, "session_close_cancels_the_queue", steps)

      assert %{messages: messages} = ClaudeGolden.last_result(transcript)
      assert Enum.map(messages, & &1["id"]) == ["acp-prompt", "acp-prompt-2"]
    end

    test "session_delete_cancels_the_queue" do
      session = Flows.session_uuid(1)

      steps =
        [
          Flows.session_jsonl(session, Flows.summary_entries("delete me")),
          Flows.session_resume("acp-resume", session),
          Flows.prompt("acp-prompt", "first"),
          Flows.prompt("acp-prompt-2", "second"),
          {:outbound,
           %{
             "jsonrpc" => "2.0",
             "id" => "acp-delete",
             "method" => "session/delete",
             "params" => %{"sessionId" => session, "cwd" => Flows.cwd()}
           }}
        ]

      ClaudeGolden.assert_golden(@area, "session_delete_cancels_the_queue", steps)
    end

    test "a_queued_prompt_for_another_session_is_kept_by_a_scoped_cancel" do
      steps =
        turn() ++
          [
            Flows.prompt("acp-prompt-2", "second", %{"sessionId" => "other-session"}),
            Flows.cancel(),
            {:note, "The other session's prompt is still queued"},
            Flows.result()
          ]

      ClaudeGolden.assert_golden(
        @area,
        "a_queued_prompt_for_another_session_is_kept_by_a_scoped_cancel",
        steps
      )
    end
  end

  describe "control requests" do
    test "read_file_round_trips_through_the_client" do
      steps =
        turn() ++
          [
            Flows.read_file_request(),
            Flows.reply_last(%{"content" => "# Notes\n"})
          ]

      transcript =
        ClaudeGolden.assert_golden(@area, "read_file_round_trips_through_the_client", steps)

      assert [%{"method" => "fs/read_text_file"}] = acp_requests(transcript)

      assert %{writes: [%{"response" => %{"response" => %{"contents" => "# Notes\n"}}}]} =
               ClaudeGolden.last_result(transcript)
    end

    test "read_file_accepts_the_contents_spelling_and_abs_path" do
      steps =
        turn() ++
          [
            Flows.read_file_request(),
            Flows.reply_last(%{"contents" => "body", "absPath" => "/elsewhere/notes.md"})
          ]

      ClaudeGolden.assert_golden(
        @area,
        "read_file_accepts_the_contents_spelling_and_abs_path",
        steps
      )
    end

    test "read_file_without_content_answers_empty" do
      steps = turn() ++ [Flows.read_file_request(), Flows.reply_last(%{})]

      ClaudeGolden.assert_golden(@area, "read_file_without_content_answers_empty", steps)
    end

    test "read_file_honors_the_max_bytes_limit" do
      steps =
        turn() ++
          [
            {:note,
             "ACP has line/limit fields rather than a byte cap; the adapter retains " <>
               "max_bytes and validates the correlated response before answering Claude"},
            Flows.read_file_request("req-read", %{"max_bytes" => 4}),
            Flows.reply_last(%{"content" => "body"})
          ]

      transcript =
        ClaudeGolden.assert_golden(@area, "read_file_honors_the_max_bytes_limit", steps)

      assert [%{"params" => params}] = acp_requests(transcript)
      assert Map.keys(params) == ["path", "sessionId"]

      assert %{writes: [%{"response" => %{"response" => %{"contents" => "body"}}}]} =
               ClaudeGolden.last_result(transcript)
    end

    test "a_read_file_error_becomes_a_control_error" do
      steps =
        turn() ++
          [
            Flows.read_file_request(),
            Flows.error_reply(%{"code" => -32_002, "message" => "permission denied"})
          ]

      transcript =
        ClaudeGolden.assert_golden(@area, "a_read_file_error_becomes_a_control_error", steps)

      assert %{writes: [%{"response" => %{"error" => "permission denied"}}]} =
               ClaudeGolden.last_result(transcript)
    end

    test "an_error_without_a_message_uses_the_default_text" do
      steps = turn() ++ [Flows.read_file_request(), Flows.error_reply(%{"code" => -1})]

      ClaudeGolden.assert_golden(@area, "an_error_without_a_message_uses_the_default_text", steps)
    end

    test "an_unsupported_control_subtype_is_refused" do
      steps =
        turn() ++
          [
            {:inbound,
             %{
               "type" => "control_request",
               "request_id" => "req-x",
               "request" => %{"subtype" => "hook_callback", "callback_id" => "h1"}
             }}
          ]

      transcript =
        ClaudeGolden.assert_golden(@area, "an_unsupported_control_subtype_is_refused", steps)

      assert %{tag: :skip_and_write, writes: [%{"response" => %{"subtype" => "error"}}]} =
               ClaudeGolden.last_result(transcript)
    end

    test "a_malformed_control_request_is_refused" do
      steps =
        turn() ++
          [
            {:inbound,
             %{"type" => "control_request", "request_id" => "req-y", "request" => %{"no" => 1}}}
          ]

      transcript =
        ClaudeGolden.assert_golden(@area, "a_malformed_control_request_is_refused", steps)

      assert %{writes: [%{"response" => %{"error" => "Malformed Claude SDK control request"}}]} =
               ClaudeGolden.last_result(transcript)
    end

    test "a_control_request_without_a_request_key_is_skipped" do
      steps =
        turn() ++ [{:inbound, %{"type" => "control_request", "request_id" => "req-z"}}]

      ClaudeGolden.assert_golden(
        @area,
        "a_control_request_without_a_request_key_is_skipped",
        steps
      )
    end
  end

  describe "late and unknown responses" do
    test "a_cancelled_client_request_drops_its_late_reply" do
      steps =
        turn() ++
          [
            Flows.can_use_tool("req-1"),
            Flows.control_cancel("req-1"),
            {:note, "The pending request is gone, so the client's reply writes nothing"},
            Flows.select("allow_once")
          ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "a_cancelled_client_request_drops_its_late_reply",
          steps
        )

      assert %{tag: :ok, skipped: true} = ClaudeGolden.last_result(transcript)
    end

    test "a_control_cancel_for_an_unknown_request_changes_nothing" do
      steps =
        turn() ++
          [
            Flows.can_use_tool("req-1"),
            Flows.control_cancel("req-does-not-exist"),
            Flows.select("allow_once")
          ]

      ClaudeGolden.assert_golden(
        @area,
        "a_control_cancel_for_an_unknown_request_changes_nothing",
        steps
      )
    end

    test "a_duplicate_reply_is_dropped" do
      steps =
        turn() ++ [Flows.can_use_tool(), Flows.select("allow_once"), Flows.select("reject_once")]

      transcript = ClaudeGolden.assert_golden(@area, "a_duplicate_reply_is_dropped", steps)

      assert %{tag: :ok, skipped: true} = ClaudeGolden.last_result(transcript)
    end

    test "a_reply_for_an_id_that_was_never_issued_is_dropped" do
      steps =
        turn() ++
          [
            Flows.can_use_tool(),
            {:outbound,
             %{
               "jsonrpc" => "2.0",
               "id" => "acp-never-issued",
               "result" => %{"outcome" => %{"outcome" => "selected", "optionId" => "allow_once"}}
             }},
            {:note, "The real request is still pending and can be answered afterwards"},
            Flows.select("allow_once")
          ]

      ClaudeGolden.assert_golden(
        @area,
        "a_reply_for_an_id_that_was_never_issued_is_dropped",
        steps
      )
    end

    test "a_response_that_is_neither_result_nor_error_is_dropped" do
      steps =
        turn() ++
          [
            Flows.can_use_tool(),
            {:outbound, %{"jsonrpc" => "2.0", "id" => "acp-weird", "outcome" => "selected"}}
          ]

      ClaudeGolden.assert_golden(
        @area,
        "a_response_that_is_neither_result_nor_error_is_dropped",
        steps
      )
    end
  end

  describe "skipped traffic" do
    test "unknown_methods_and_notifications_are_skipped" do
      steps =
        turn() ++
          [
            {:outbound,
             %{
               "jsonrpc" => "2.0",
               "id" => "acp-x",
               "method" => "session/unheard_of",
               "params" => %{}
             }},
            {:outbound, %{"jsonrpc" => "2.0", "method" => "notifications/progress"}},
            {:outbound, %{"jsonrpc" => "2.0", "params" => %{"anything" => true}}}
          ]

      transcript =
        ClaudeGolden.assert_golden(@area, "unknown_methods_and_notifications_are_skipped", steps)

      assert [%{tag: :ok, skipped: true}, %{tag: :ok, skipped: true}, %{tag: :ok, skipped: true}] =
               transcript |> Enum.take(-3) |> Enum.map(& &1.result)
    end

    test "unparsable_lines_are_skipped" do
      steps =
        turn() ++
          [
            {:inbound_raw, ""},
            {:inbound_raw, "\n"},
            {:inbound_raw, "   "},
            {:inbound_raw, "{not json"},
            {:inbound_raw, "[1, 2, 3]\n"},
            {:inbound_raw, "\"a string\""}
          ]

      transcript = ClaudeGolden.assert_golden(@area, "unparsable_lines_are_skipped", steps)

      assert ClaudeGolden.messages(transcript) == []
    end

    test "an_initialize_request_is_answered_by_the_bridge" do
      steps = [
        {:note, "initialize only captures client capabilities; the bridge replies"},
        Flows.initialize("acp-init", %{"elicitation" => %{"form" => %{}}})
      ]

      transcript =
        ClaudeGolden.assert_golden(
          @area,
          "an_initialize_request_is_answered_by_the_bridge",
          steps
        )

      assert %{tag: :ok, skipped: true} = ClaudeGolden.last_result(transcript)
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp turn do
    [Flows.session_new(), Flows.prompt("acp-prompt", "first")]
  end

  # A background task ended and Claude Code started a turn on its own; the
  # client's prompt arrives while that turn streams, so it is written at once
  # and waits in Claude Code's queue.
  defp autonomous_turn_then_prompt do
    [
      Flows.session_new(),
      Flows.text_delta("The build finished. "),
      Flows.prompt("acp-prompt", "first")
    ]
  end

  # The result Claude Code writes for a turn an `interrupt` stopped, as the
  # bundled CLI does (claude-agent-acp
  # `src/tests/interrupt-queued-prompt-integration.test.ts`): never a
  # "cancelled" stop reason, which is no Anthropic API stop reason.
  defp interrupted_result(overrides) do
    Map.merge(
      %{
        "subtype" => "error_during_execution",
        "is_error" => true,
        "terminal_reason" => "aborted_streaming",
        "errors" => []
      },
      overrides
    )
  end

  defp acp_requests(transcript) do
    transcript
    |> ClaudeGolden.messages()
    |> Enum.filter(&(Map.has_key?(&1, "method") and Map.has_key?(&1, "id")))
  end

  defp prompt_responses(transcript) do
    transcript
    |> ClaudeGolden.messages()
    |> Enum.filter(&(Map.has_key?(&1, "result") and String.starts_with?(&1["id"], "acp-prompt")))
  end
end
