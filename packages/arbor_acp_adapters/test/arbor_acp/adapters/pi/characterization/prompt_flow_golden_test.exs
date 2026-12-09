defmodule Arbor.ACP.Adapters.Pi.PromptFlowGoldenTest do
  @moduledoc """
  Characterization gate for the Pi ACP adapter's prompt scheduling (area P4
  of `docs/POST_1_0_MAINTENANCE_PLAN.md`, "Pi adapter restructuring" /
  "Characterization gate": prompt queue, steering, follow-up, cancellation,
  and subprocess-exit behavior).

  Each test drives `Arbor.ACP.Adapters.Pi` through `Arbor.ACP.Test.PiGolden` and
  compares the recorded transcript against a committed fixture under
  `test/fixtures/acp/pi/prompt_flow/`. The fixtures pin:

    * a prompt settling on `agent_settled` with `stopReason: "end_turn"`,
      the accumulated text and the last `agent_end` usage;
    * prompts arriving while one is active being queued with a
      `Queued message (position N).` notice and a `queueDepth` info update,
      the next queued prompt starting on settlement (with its own notice,
      `prompt` write and `msg-N` id) and queued slash commands being sent
      verbatim as prompt text rather than routed;
    * `session/cancel` writing `abort`, answering every queued prompt with
      `stopReason: "cancelled"`, emitting the `Cleared queued prompts.`
      notice only when something was queued, and settling the active prompt
      as `cancelled`; a cancel with nothing active still writes `abort` and
      the flag does not leak into the next prompt;
    * a failed `prompt` response answering the ACP request with an error
      and leaving queued prompts stranded until the next settlement, and a
      stray `agent_settled` with no pending prompt being skipped;
    * `/steering` and `/follow-up` slash commands (get, set, usage) and the
      `steering_mode` / `follow_up_mode` config options writing the
      matching `set_*_mode` messages, and a steering command issued while a
      prompt is active being queued like any other prompt;
    * subprocess exit (`exit_status` and `:closed`) failing the active
      prompt and every pending control group with `-32603 Pi process
      exited: <reason>` and cancelling queued prompts, in that order, with
      nothing emitted when nothing was pending; in managed mode the same
      through a real fake-`pi` exit, after which prompts fail with
      `:no_active_pi_session` until a new session respawns the process,
      and a buffered partial frame at exit being dropped;
    * `session/close` and `shutdown` discarding the active prompt and queue
      silently while the `msg-N` counter keeps counting, a later prompt for
      the closed session failing with `-32602` until a new session opens,
      and unrelated adapter messages being skipped;
    * a prompt Pi answers with `disposition: "handled"` and no `agent_start`
      before the reply to the `get_state` the adapter then sends
      (an extension command) settling at that reply with `end_turn`, or
      `cancelled` after a `session/cancel`, and starting the next queued
      prompt; the same replies releasing a turn a setup aborted; and a
      `handled` reply before or after `agent_start` waiting for
      `agent_settled`;
    * a failed turn (an assistant `message_end` with `stopReason: "error"`,
      an `auto_retry_end` with `success: false`, a failed or aborted
      non-manual `compaction_end`) answering with `-32603` and the
      provider's message (`429: <message>`, `(after N retries)`), or
      `-32000` with the auth methods for a rejected credential; a later
      successful `message_end` clearing the failure; a cancel still
      answering `cancelled`; and the next queued prompt starting.

  Stream-event conversion is characterized by the stream_events area and
  slash-command expansion by the slash_commands area.

  Mutation check (2026-09-20): changing the settled `stopReason` for a
  cancel-requested prompt from `"cancelled"` to `"end_turn"` fails
  `cancel_with_active_prompt_settles_as_cancelled`.

  Mutation check (2026-12-08): settling on a `handled` reply even after
  `agent_start` fails `handled_reply_after_agent_start_waits_for_agent_settled`;
  keeping the failure after a normal `message_end` fails
  `a_retry_that_recovers_clears_the_failure`; answering a recorded failure
  before a requested cancel fails `a_cancelled_failed_turn_answers_cancelled`.

  To regenerate a fixture after an intentional behavior change, run the test
  with `PI_GOLDEN=update mix test <this file>[:line]`; that run rewrites the
  fixture and fails on purpose, so review the diff and re-run without the
  variable to confirm.
  """

  use ExUnit.Case, async: true

  alias Arbor.ACP.Test.PiGolden
  alias Arbor.ACP.Test.PiGolden.Flows

  @area "prompt_flow"

  defp responses(transcript) do
    transcript |> PiGolden.messages() |> Enum.filter(&Map.has_key?(&1, "id"))
  end

  defp chunk_texts(transcript) do
    transcript
    |> PiGolden.messages()
    |> Enum.map(&get_in(&1, ["params", "update", "content", "text"]))
    |> Enum.reject(&is_nil/1)
  end

  defp close_session(acp_id),
    do:
      {:outbound,
       %{"method" => "session/close", "id" => acp_id, "params" => %{"sessionId" => "pi-session"}}}

  describe "prompt queue" do
    test "prompt_settles_with_end_turn_text_and_usage" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "hello"),
            Flows.text_delta("Hi "),
            Flows.text_delta("there"),
            Flows.agent_end(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "prompt_settles_with_end_turn_text_and_usage", steps)

      assert %{
               messages: [
                 %{
                   "id" => 2,
                   "result" => %{
                     "stopReason" => "end_turn",
                     "usage" => %{"inputTokens" => 10, "outputTokens" => 4},
                     "_meta" => %{
                       "ex_mcp" => %{"text" => "Hi there", "sessionId" => "pi-session"}
                     }
                   }
                 }
               ]
             } = PiGolden.last_result(transcript)
    end

    test "prompts_while_active_are_queued_and_started_in_order" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "first"),
            Flows.prompt(3, "second"),
            Flows.prompt(4, "third"),
            Flows.text_delta("one"),
            Flows.agent_settled(),
            Flows.text_delta("two"),
            Flows.agent_settled(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "prompts_while_active_are_queued_and_started_in_order",
          steps
        )

      assert [
               "Queued message (position 1).",
               "Queued message (position 2).",
               "one",
               "Starting queued message. (1 remaining)",
               "two",
               "Starting queued message. (0 remaining)"
             ] = chunk_texts(transcript)

      assert [
               %{"id" => "msg-1", "message" => "first"},
               %{"id" => "msg-2", "message" => "second"},
               %{"id" => "msg-3", "message" => "third"}
             ] = transcript |> PiGolden.writes() |> Enum.filter(&(&1["type"] == "prompt"))

      assert [%{"id" => 1}, %{"id" => 2}, %{"id" => 3}, %{"id" => 4}] = responses(transcript)
    end

    test "queued_slash_command_is_sent_verbatim_when_started" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "first"),
            Flows.prompt(3, "/compact keep tests"),
            Flows.prompt(4, [
              %{"type" => "text", "text" => "look"},
              %{"type" => "image", "mimeType" => "image/png", "data" => "abc"}
            ]),
            Flows.agent_settled(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "queued_slash_command_is_sent_verbatim_when_started", steps)

      assert [
               %{"id" => "msg-1", "message" => "first"},
               %{"id" => "msg-2", "message" => "/compact keep tests"},
               %{"id" => "msg-3", "message" => "look", "images" => [%{"mimeType" => "image/png"}]}
             ] = transcript |> PiGolden.writes() |> Enum.filter(&(&1["type"] == "prompt"))
    end

    test "failed_prompt_starts_the_next_queued_prompt" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "first"),
            Flows.prompt(3, "second"),
            {:note,
             "Pi runs no turn for a prompt it refused, so the queued prompt starts at once"},
            {:respond_error, "prompt", "model failed"},
            Flows.agent_settled(),
            Flows.prompt(4, "third"),
            Flows.agent_settled(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "failed_prompt_starts_the_next_queued_prompt", steps)

      assert [
               %{"id" => 2, "error" => %{"message" => "model failed"}},
               %{"id" => 3, "result" => %{"stopReason" => "end_turn"}},
               %{"id" => 4, "result" => %{"stopReason" => "end_turn"}}
             ] = responses(transcript) |> Enum.drop(1)

      assert ["first", "second", "third"] =
               for(
                 %{"type" => "prompt", "message" => message} <- PiGolden.writes(transcript),
                 do: message
               )
    end

    test "settlement_without_a_pending_prompt_is_skipped" do
      steps =
        Flows.open_session(1) ++
          [Flows.agent_settled(), Flows.agent_end(), Flows.agent_settled()]

      transcript =
        PiGolden.assert_golden(@area, "settlement_without_a_pending_prompt_is_skipped", steps)

      assert Enum.all?(Enum.take(transcript, -3), &match?(%{tag: :skip}, &1.result))
    end
  end

  describe "cancellation" do
    test "cancel_with_active_prompt_settles_as_cancelled" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "hello"),
            Flows.text_delta("partial"),
            Flows.cancel(),
            Flows.agent_end(),
            Flows.agent_settled(),
            {:note, "The cancel flag does not leak into the next prompt"},
            Flows.prompt(3, "again"),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "cancel_with_active_prompt_settles_as_cancelled", steps)

      assert %{tag: :messages_and_write, messages: [], writes: [%{"type" => "abort"}]} =
               Enum.at(transcript, 9).result

      assert [
               %{
                 "id" => 2,
                 "result" => %{
                   "stopReason" => "cancelled",
                   "_meta" => %{"ex_mcp" => %{"text" => "partial"}}
                 }
               },
               %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}
             ] = responses(transcript) |> Enum.drop(1)
    end

    test "cancel_clears_the_queue_and_answers_queued_prompts" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "first"),
            Flows.prompt(3, "second"),
            Flows.prompt(4, "third"),
            Flows.cancel(),
            Flows.agent_settled(),
            Flows.cancel()
          ]

      transcript =
        PiGolden.assert_golden(@area, "cancel_clears_the_queue_and_answers_queued_prompts", steps)

      assert %{
               tag: :messages_and_write,
               messages: [
                 %{"id" => 3, "result" => %{"stopReason" => "cancelled"}},
                 %{"id" => 4, "result" => %{"stopReason" => "cancelled"}},
                 %{
                   "params" => %{
                     "update" => %{"content" => %{"text" => "Cleared queued prompts."}}
                   }
                 },
                 %{
                   "params" => %{
                     "update" => %{
                       "_meta" => %{
                         "ex_mcp" => %{"pi" => %{"queueDepth" => 0, "running" => true}}
                       }
                     }
                   }
                 }
               ],
               writes: [%{"type" => "abort"}]
             } = Enum.at(transcript, 10).result

      assert %{messages: [%{"id" => 2, "result" => %{"stopReason" => "cancelled"}}]} =
               Enum.at(transcript, 11).result

      assert %{tag: :messages_and_write, messages: [], writes: [%{"type" => "abort"}]} =
               PiGolden.last_result(transcript)
    end

    test "cancel_before_any_session_writes_abort_with_default_session" do
      steps = [
        Flows.cancel(%{}),
        Flows.prompt(1, "x", %{"sessionId" => nil}),
        Flows.prompt(2, "y", %{"sessionId" => nil}),
        Flows.cancel(%{})
      ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "cancel_before_any_session_writes_abort_with_default_session",
          steps
        )

      assert %{messages: [%{"id" => 2}, %{"params" => %{"sessionId" => "default"}}, _]} =
               PiGolden.last_result(transcript)
    end
  end

  describe "prompts Pi handles without a model run" do
    test "handled_prompt_settles_with_end_turn_and_starts_the_queued_prompt" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/ext go"),
            Flows.prompt(3, "second"),
            {:note,
             "An extension command consumed the input: Pi sends no agent_start and no agent_settled"},
            Flows.prompt_reply("handled"),
            {:note, "The get_state round trip shows that no run started: the turn is over"},
            {:respond, "get_state", Flows.state_data()},
            Flows.prompt_reply("started"),
            Flows.agent_start(),
            Flows.text_delta("two"),
            Flows.agent_end(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "handled_prompt_settles_with_end_turn_and_starts_the_queued_prompt",
          steps
        )

      assert %{
               step: %{kind: :inbound, message: %{"data" => %{"disposition" => "handled"}}},
               result: %{tag: :skip_and_write, writes: [%{"type" => "get_state"}]}
             } = Enum.at(transcript, 10)

      assert %{
               tag: :messages_and_write,
               messages: [
                 %{"id" => 2, "result" => %{"stopReason" => "end_turn", "usage" => %{}}},
                 _starting,
                 _queue_info
               ],
               writes: [%{"type" => "prompt", "id" => "msg-2", "message" => "second"}]
             } = Enum.at(transcript, 12).result

      assert [
               %{"id" => 2, "result" => %{"stopReason" => "end_turn"}},
               %{
                 "id" => 3,
                 "result" => %{
                   "stopReason" => "end_turn",
                   "_meta" => %{"ex_mcp" => %{"text" => "two"}}
                 }
               }
             ] = responses(transcript) |> Enum.drop(1)
    end

    test "handled_reply_after_agent_start_waits_for_agent_settled" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/ext run"),
            {:note, "The extension command started a model run of its own"},
            Flows.agent_start(),
            Flows.prompt_reply("handled"),
            Flows.text_delta("ran"),
            Flows.agent_end(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "handled_reply_after_agent_start_waits_for_agent_settled",
          steps
        )

      assert %{
               step: %{kind: :inbound, message: %{"data" => %{"disposition" => "handled"}}},
               result: %{tag: :skip}
             } = Enum.at(transcript, 10)

      assert [
               %{
                 "id" => 2,
                 "result" => %{
                   "stopReason" => "end_turn",
                   "_meta" => %{"ex_mcp" => %{"text" => "ran"}}
                 }
               }
             ] = responses(transcript) |> Enum.drop(1)

      assert %{messages: [%{"id" => 2}]} = PiGolden.last_result(transcript)
    end

    test "handled_reply_before_agent_start_waits_for_agent_settled" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/ext run"),
            {:note,
             "The extension command started a run it did not wait for: Pi answers the " <>
               "prompt before that run's agent_start"},
            Flows.prompt_reply("handled"),
            Flows.agent_start(),
            {:respond, "get_state", Flows.state_data()},
            Flows.text_delta("ran"),
            Flows.agent_end(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "handled_reply_before_agent_start_waits_for_agent_settled",
          steps
        )

      assert [
               %{
                 "id" => 2,
                 "result" => %{
                   "stopReason" => "end_turn",
                   "_meta" => %{"ex_mcp" => %{"text" => "ran"}}
                 }
               }
             ] = responses(transcript) |> Enum.drop(1)

      assert %{messages: [%{"id" => 2}]} = PiGolden.last_result(transcript)
    end

    test "handled_prompt_cancelled_before_the_reply_answers_cancelled" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/ext wait"),
            Flows.cancel(),
            Flows.prompt_reply("handled"),
            {:respond, "get_state", Flows.state_data()},
            Flows.prompt(3, "next")
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "handled_prompt_cancelled_before_the_reply_answers_cancelled",
          steps
        )

      assert [%{"id" => 2, "result" => %{"stopReason" => "cancelled"}}] =
               responses(transcript) |> Enum.drop(1)

      assert %{writes: [%{"type" => "prompt", "message" => "next"}]} =
               PiGolden.last_result(transcript)
    end

    test "a_setup_during_the_handled_check_still_releases_the_turn" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/ext noop"),
            Flows.prompt_reply("handled"),
            {:note, "A setup answers the prompt as cancelled while the get_state check is out"},
            Flows.session_new(3),
            {:respond, "new_session", %{}},
            {:respond, "get_state", Flows.state_data()},
            {:respond, "get_available_models", %{"models" => Flows.models()}},
            {:respond, "get_available_thinking_levels", %{"levels" => ~w(off low medium high)}},
            {:respond, "get_commands", %{"commands" => []}},
            {:note, "The check's reply still ends the turn, so the next prompt is written"},
            {:inbound,
             fn transcript ->
               # Writes: the session open's get_state, the check, the setup's.
               check =
                 for(%{"type" => "get_state", "id" => id} <- PiGolden.writes(transcript), do: id)
                 |> Enum.at(-2)

               %{
                 "type" => "response",
                 "id" => check,
                 "command" => "get_state",
                 "success" => true,
                 "data" => Flows.state_data()
               }
             end},
            Flows.prompt(4, "after")
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "a_setup_during_the_handled_check_still_releases_the_turn",
          steps
        )

      assert %{writes: [%{"type" => "prompt", "message" => "after"}]} =
               PiGolden.last_result(transcript)
    end

    test "handled_reply_releases_the_turn_a_setup_aborted" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/ext wait"),
            {:note, "The setup answers the prompt as cancelled; its turn still holds the queue"},
            Flows.session_new(3),
            {:respond, "new_session", %{}},
            {:respond, "get_state", Flows.state_data()},
            {:respond, "get_available_models", %{"models" => Flows.models()}},
            {:respond, "get_available_thinking_levels", %{"levels" => ~w(off low medium high)}},
            {:respond, "get_commands", %{"commands" => []}},
            Flows.prompt(4, "after"),
            {:respond, "prompt", %{"disposition" => "handled"}},
            {:respond, "get_state", Flows.state_data()}
          ]

      transcript =
        PiGolden.assert_golden(@area, "handled_reply_releases_the_turn_a_setup_aborted", steps)

      assert ["/ext wait", "after"] =
               for(
                 %{"type" => "prompt", "message" => message} <- PiGolden.writes(transcript),
                 do: message
               )

      assert %{
               tag: :messages_and_write,
               writes: [%{"type" => "prompt", "id" => "msg-2", "message" => "after"}]
             } = PiGolden.last_result(transcript)
    end
  end

  describe "failed turns" do
    test "provider_error_fails_the_turn_with_the_provider_message" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "first"),
            Flows.prompt(3, "second"),
            Flows.text_delta("Partial answer"),
            Flows.message_end("error", ~s(429 {"error":{"message":"rate limited"}})),
            Flows.agent_end(),
            Flows.agent_settled(),
            {:note, "The failure does not leak into the queued prompt"},
            Flows.message_end("stop"),
            Flows.agent_end(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "provider_error_fails_the_turn_with_the_provider_message",
          steps
        )

      assert [
               %{"id" => 2, "error" => %{"code" => -32_603, "message" => "429: rate limited"}},
               %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}
             ] = responses(transcript) |> Enum.drop(1)

      refute Map.has_key?(hd(responses(transcript) |> Enum.drop(1))["error"], "data")
      assert "Partial answer" in chunk_texts(transcript)
    end

    test "authentication_failure_in_a_turn_asks_for_login_with_the_provider_message" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "hello"),
            Flows.message_end(
              "error",
              ~s(401: {"error":{"message":"Your authentication token is invalid."}})
            ),
            Flows.agent_end(),
            Flows.agent_settled(),
            Flows.prompt(3, "again"),
            Flows.message_end("error", "403 Forbidden: Extra usage billing is required"),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "authentication_failure_in_a_turn_asks_for_login_with_the_provider_message",
          steps
        )

      assert [
               %{
                 "id" => 2,
                 "error" => %{
                   "code" => -32_000,
                   "message" => "401: Your authentication token is invalid.",
                   "data" => %{"authMethods" => [%{"id" => "pi_terminal_login"}]}
                 }
               },
               %{
                 "id" => 3,
                 "error" => %{
                   "code" => -32_603,
                   "message" => "403 Forbidden: Extra usage billing is required"
                 }
               }
             ] = responses(transcript) |> Enum.drop(1)
    end

    test "a_retry_that_recovers_clears_the_failure" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "hello"),
            Flows.message_end("error", "503 Service unavailable"),
            {:inbound, %{"type" => "auto_retry_start", "attempt" => 1, "maxAttempts" => 3}},
            Flows.text_delta("recovered"),
            Flows.message_end("stop"),
            {:inbound, %{"type" => "auto_retry_end", "attempt" => 1, "success" => true}},
            Flows.agent_end(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "a_retry_that_recovers_clears_the_failure", steps)

      assert [%{"id" => 2, "result" => %{"stopReason" => "end_turn"}}] =
               responses(transcript) |> Enum.drop(1)

      assert "Retry finished, resuming." in chunk_texts(transcript)
    end

    test "retries_that_give_up_fail_with_the_final_error_and_the_retry_count" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "first"),
            Flows.prompt(3, "second"),
            Flows.message_end("error", "overloaded"),
            {:inbound,
             %{
               "type" => "auto_retry_end",
               "attempt" => 3,
               "success" => false,
               "finalError" => "Provider unavailable"
             }},
            Flows.agent_end(),
            {:note, "A failed prompt still starts the next queued prompt"},
            Flows.agent_settled(),
            Flows.message_end("error", ~s(503 {"message":"Service unavailable"})),
            {:inbound, %{"type" => "auto_retry_end", "attempt" => 1, "success" => false}},
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "retries_that_give_up_fail_with_the_final_error_and_the_retry_count",
          steps
        )

      assert [
               %{
                 "id" => 2,
                 "error" => %{
                   "code" => -32_603,
                   "message" => "Provider unavailable (after 3 retries)"
                 }
               },
               %{
                 "id" => 3,
                 "error" => %{
                   "code" => -32_603,
                   "message" => "503: Service unavailable (after 1 retry)"
                 }
               }
             ] = responses(transcript) |> Enum.drop(1)

      refute "Retry finished, resuming." in chunk_texts(transcript)
      assert "Starting queued message. (0 remaining)" in chunk_texts(transcript)
    end

    test "failed_automatic_compaction_fails_the_turn_and_manual_compaction_does_not" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "overflow"),
            {:inbound,
             %{
               "type" => "compaction_end",
               "reason" => "overflow",
               "aborted" => false,
               "willRetry" => false,
               "errorMessage" => "Context overflow recovery failed: summary too long"
             }},
            Flows.agent_settled(),
            Flows.prompt(3, "threshold"),
            {:inbound,
             %{
               "type" => "compaction_end",
               "reason" => "threshold",
               "aborted" => true,
               "willRetry" => false
             }},
            Flows.agent_settled(),
            Flows.prompt(4, "manual"),
            {:inbound,
             %{
               "type" => "compaction_end",
               "reason" => "manual",
               "aborted" => false,
               "willRetry" => false,
               "errorMessage" => "Compaction failed: busy"
             }},
            {:inbound,
             %{
               "type" => "compaction_end",
               "reason" => "threshold",
               "result" => %{"summary" => "s", "tokensBefore" => 10},
               "aborted" => false,
               "willRetry" => false
             }},
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "failed_automatic_compaction_fails_the_turn_and_manual_compaction_does_not",
          steps
        )

      assert [
               %{
                 "id" => 2,
                 "error" => %{
                   "code" => -32_603,
                   "message" => "Context overflow recovery failed: summary too long"
                 }
               },
               %{
                 "id" => 3,
                 "error" => %{"code" => -32_603, "message" => "Compaction was cancelled."}
               },
               %{"id" => 4, "result" => %{"stopReason" => "end_turn"}}
             ] = responses(transcript) |> Enum.drop(1)
    end

    test "a_cancelled_failed_turn_answers_cancelled" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "hello"),
            Flows.message_end("error", "500 Internal server error"),
            Flows.cancel(),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "a_cancelled_failed_turn_answers_cancelled", steps)

      assert [%{"id" => 2, "result" => %{"stopReason" => "cancelled"}}] =
               responses(transcript) |> Enum.drop(1)
    end
  end

  describe "steering and follow-up" do
    test "steering_slash_command_get_set_and_usage" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/steering"),
            {:respond, "get_state", %{"steeringMode" => "one-at-a-time"}},
            Flows.prompt(3, "/steering"),
            {:respond, "get_state", %{}},
            Flows.prompt(4, "/steering one-at-a-time"),
            {:respond, "set_steering_mode", %{}},
            Flows.prompt(5, "/steering all extra"),
            {:respond, "set_steering_mode", %{}},
            Flows.prompt(6, "/steering sometimes")
          ]

      transcript =
        PiGolden.assert_golden(@area, "steering_slash_command_get_set_and_usage", steps)

      assert [
               "Steering mode: one-at-a-time",
               "Steering mode: unknown",
               "Steering mode set to: one-at-a-time",
               "Steering mode set to: all",
               "Usage: /steering all | /steering one-at-a-time"
             ] = chunk_texts(transcript)

      assert [%{"mode" => "one-at-a-time"}, %{"mode" => "all"}] =
               transcript
               |> PiGolden.writes()
               |> Enum.filter(&(&1["type"] == "set_steering_mode"))
    end

    test "follow_up_slash_command_get_set_and_usage" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "/follow-up"),
            {:respond, "get_state", %{"followUpMode" => "all"}},
            Flows.prompt(3, "/follow-up one-at-a-time"),
            {:respond, "set_follow_up_mode", %{}},
            Flows.prompt(4, "/follow-up never")
          ]

      transcript =
        PiGolden.assert_golden(@area, "follow_up_slash_command_get_set_and_usage", steps)

      assert [
               "Follow-up mode: all",
               "Follow-up mode set to: one-at-a-time",
               "Usage: /follow-up all | /follow-up one-at-a-time"
             ] = chunk_texts(transcript)
    end

    test "steering_and_follow_up_config_options_write_mode_notifications" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.set_config(2, "steering_mode", "one-at-a-time"),
            Flows.set_config(3, "steering_mode", "all"),
            Flows.set_config(4, "follow_up_mode", "one-at-a-time"),
            Flows.set_config(5, "steering_mode", "never"),
            Flows.set_config(6, "follow_up_mode", true)
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "steering_and_follow_up_config_options_write_mode_notifications",
          steps
        )

      assert [
               %{tag: :ok, writes: [%{"type" => "set_steering_mode", "mode" => "one-at-a-time"}]},
               %{tag: :ok, writes: [%{"type" => "set_steering_mode", "mode" => "all"}]},
               %{
                 tag: :ok,
                 writes: [%{"type" => "set_follow_up_mode", "mode" => "one-at-a-time"}]
               },
               %{tag: :error, error: "Unknown Pi config option: steering_mode"},
               %{tag: :error, error: "Unknown Pi config option: follow_up_mode"}
             ] = Enum.map(Enum.take(transcript, -5), & &1.result)
    end

    test "steering_command_while_a_prompt_is_active_is_queued" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "working"),
            Flows.prompt(3, "/steering one-at-a-time"),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "steering_command_while_a_prompt_is_active_is_queued",
          steps
        )

      assert %{"message" => "/steering one-at-a-time", "type" => "prompt"} =
               transcript |> PiGolden.writes() |> List.last()
    end
  end

  describe "subprocess exit" do
    test "exit_fails_active_prompt_and_control_groups_then_cancels_queue" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "working"),
            Flows.prompt(3, "queued one"),
            Flows.prompt(4, "queued two"),
            Flows.session_new(5),
            Flows.session_new(6),
            {:port_exit, 137},
            {:note, "Nothing is pending any more"},
            {:port_exit, 1},
            Flows.agent_settled(),
            {:respond, "get_state", Flows.state_data()}
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "exit_fails_active_prompt_and_control_groups_then_cancels_queue",
          steps
        )

      # The first session/new cancels the running and queued prompts before
      # it changes the session, so the exit fails only the two setups.
      assert %{
               messages: [
                 %{"id" => 2, "result" => %{"stopReason" => "cancelled"}},
                 %{"id" => 3, "result" => %{"stopReason" => "cancelled"}},
                 %{"id" => 4, "result" => %{"stopReason" => "cancelled"}}
               ],
               writes: [%{"type" => "abort"}, %{"type" => "new_session"}]
             } = Enum.at(transcript, 10).result

      assert %{
               messages: [
                 %{
                   "id" => 5,
                   "error" => %{"code" => -32_603, "message" => "Pi process exited: 137"}
                 },
                 %{"id" => 6, "error" => %{"message" => "Pi process exited: 137"}}
               ]
             } = Enum.at(transcript, 12).result

      assert Enum.all?(Enum.take(transcript, -3), &match?(%{tag: :skip}, &1.result))
    end

    test "port_closed_fails_the_active_prompt" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "working"),
            :port_closed,
            :port_closed,
            {:adapter_message, :unrelated},
            {:adapter_message, {:other_port, {:data, "{}\n"}}}
          ]

      transcript = PiGolden.assert_golden(@area, "port_closed_fails_the_active_prompt", steps)

      assert [
               %{
                 messages: [%{"id" => 2, "error" => %{"message" => "Pi process exited: :closed"}}]
               },
               %{tag: :skip},
               %{tag: :skip},
               %{tag: :skip}
             ] = Enum.map(Enum.take(transcript, -4), & &1.result)
    end

    test "managed_exit_fails_prompt_and_respawn_restores_service" do
      steps =
        [{:init, managed: true}] ++
          Flows.open_session(1) ++
          [
            Flows.prompt(2, "working"),
            {:port_data,
             ~s({"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"par)},
            {:port_exit, 3},
            Flows.prompt(3, "after exit"),
            Flows.cancel(),
            Flows.set_config(4, "auto_retry", false)
          ] ++
          Flows.open_session(5) ++
          [
            Flows.prompt(6, "alive again"),
            {:port_data, ~s({"type":"agent_settled"}\n)},
            :shutdown
          ]

      transcript =
        PiGolden.assert_golden(
          @area,
          "managed_exit_fails_prompt_and_respawn_restores_service",
          steps
        )

      assert %{
               messages: [%{"id" => 2, "error" => %{"message" => "Pi process exited: 3"}}],
               port: :closed
             } =
               Enum.at(transcript, 9).result

      # A cancel has nothing to answer and no Pi to abort, which is not an error.
      assert [
               %{tag: :error, error: ":no_active_pi_session"},
               %{tag: :messages, messages: []},
               %{tag: :error, error: ":no_active_pi_session"}
             ] = Enum.map(Enum.slice(transcript, 10..12), & &1.result)

      assert %{port: :spawned, pending: true, port_writes: [%{"type" => "new_session"} | _]} =
               Enum.at(transcript, 13).result

      assert %{messages: [%{"id" => 6, "result" => %{"stopReason" => "end_turn"}}]} =
               Enum.at(transcript, 20).result

      assert %{port: :closed} = PiGolden.last_result(transcript)
    end

    test "managed_session_new_replaces_the_running_process" do
      steps =
        [{:init, managed: true}] ++
          Flows.open_session(1) ++
          [Flows.prompt(2, "working")] ++
          Flows.open_session(3) ++
          [
            {:note, "The new setup answered the first session's prompt as cancelled"},
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "managed_session_new_replaces_the_running_process", steps)

      assert %{
               port: :respawned,
               messages: [%{"id" => 2, "result" => %{"stopReason" => "cancelled"}}]
             } = Enum.at(transcript, 8).result

      assert %{tag: :skip} = PiGolden.last_result(transcript)
    end
  end

  describe "close and shutdown" do
    test "close_answers_active_prompt_and_queue_as_cancelled" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "working"),
            Flows.prompt(3, "queued"),
            close_session(4),
            Flows.agent_settled(),
            {:note, "Pi still runs the closed session, but a prompt for it is refused"},
            Flows.prompt(5, "stale")
          ] ++
          Flows.open_session(6) ++
          [
            {:note, "The prompt counter is not reset by close"},
            Flows.prompt(7, "fresh"),
            Flows.agent_settled()
          ]

      transcript =
        PiGolden.assert_golden(@area, "close_answers_active_prompt_and_queue_as_cancelled", steps)

      assert [
               %{"id" => 1},
               %{"id" => 2, "result" => %{"stopReason" => "cancelled"}},
               %{"id" => 3, "result" => %{"stopReason" => "cancelled"}},
               %{"id" => 5, "error" => %{"code" => -32_602}},
               %{"id" => 6},
               %{"id" => 7, "result" => %{"stopReason" => "end_turn"}}
             ] = responses(transcript)

      refute Enum.any?(PiGolden.writes(transcript), &(&1["message"] == "stale"))

      assert %{"id" => "msg-2", "message" => "fresh"} =
               transcript |> PiGolden.writes() |> List.last()
    end

    test "managed_close_answers_the_running_prompt_as_cancelled" do
      steps =
        [{:init, managed: true}] ++
          Flows.open_session(1) ++
          [Flows.prompt(2, "working"), Flows.prompt(3, "queued"), close_session(4)]

      transcript =
        PiGolden.assert_golden(
          @area,
          "managed_close_answers_the_running_prompt_as_cancelled",
          steps
        )

      assert %{
               tag: :messages_and_reply,
               messages: [
                 %{"id" => 2, "result" => %{"stopReason" => "cancelled"}},
                 %{"id" => 3, "result" => %{"stopReason" => "cancelled"}}
               ],
               reply: %{},
               port: :closed
             } = PiGolden.last_result(transcript)
    end

    test "shutdown_discards_pending_work_silently" do
      steps =
        Flows.open_session(1) ++
          [
            Flows.prompt(2, "working"),
            Flows.session_new(3),
            :shutdown,
            Flows.agent_settled(),
            {:respond, "get_state", Flows.state_data()},
            {:port_exit, 0}
          ]

      transcript = PiGolden.assert_golden(@area, "shutdown_discards_pending_work_silently", steps)

      assert Enum.all?(Enum.take(transcript, -3), &match?(%{tag: :skip}, &1.result))
    end
  end
end
