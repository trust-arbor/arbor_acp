defmodule Arbor.ACP.Adapters.Pi.PromptErrorTest do
  # The cases follow pi-acp's test/unit/prompt-error.test.ts (b1783f3).
  use ExUnit.Case, async: true

  alias Arbor.ACP.Adapters.Pi.PromptError

  test "a missing or rejected credential asks for login and keeps the provider message" do
    for reason <- [
          "401 Your authentication token is invalid.",
          "Unauthorized",
          "Authentication failed",
          "authentication_error: invalid x-api-key",
          "Invalid API key",
          "Incorrect API key provided",
          "Your token has expired",
          "API key not configured",
          "No API key found for anthropic.",
          "Missing credentials",
          ~s(Authentication failed for "anthropic". Run '/login anthropic' to re-authenticate.)
        ] do
      assert PromptError.from_reason(reason) == %{auth?: true, message: reason}, reason
    end
  end

  test "quota, billing, configuration and permission failures do not ask for login" do
    for reason <- [
          "API key monthly quota exceeded",
          "429: API key rate limit reached",
          "403: Extra Usage billing is required",
          "403 Forbidden",
          "HTTP 403 forbidden",
          "Permission denied",
          "Provider is not configured",
          "no key configured",
          "Request 4012 exceeded the monthly quota"
        ] do
      assert PromptError.from_reason(reason) == %{auth?: false, message: reason}, reason
    end
  end

  test "a status and JSON body become the status and the body's message" do
    assert %{auth?: false, message: "429: Monthly usage limit reached. Resets in 9 days."} =
             PromptError.from_reason(
               ~s(429: {"type":"GoUsageLimitError","message":"Monthly usage limit reached. Resets in 9 days.","headers":{"Authorization":"private"}})
             )

    assert %{auth?: false, message: "529: Overloaded"} =
             PromptError.from_reason(
               ~s(529 {"error":{"type":"overloaded_error","message":"Overloaded"}})
             )

    assert %{auth?: false, message: "rate limited"} =
             PromptError.from_reason(~s({"error":"rate limited"}))

    assert %{auth?: true, message: "401: Invalid API key: " <> _} =
             PromptError.from_reason(
               ~s(401: {"error":{"message":"Invalid API key: abc"},"headers":{"secret":"private"}})
             )
  end

  test "text that only looks like JSON is kept" do
    assert %{message: "500 {not json}"} = PromptError.from_reason("500 {not json}")
    assert %{message: "see {details} below"} = PromptError.from_reason("see {details} below")
  end

  test "a missing reason gets the fallback and never serializes the payload" do
    for value <- [
          nil,
          "",
          "  ",
          42,
          %{"headers" => %{"authorization" => "private"}},
          ~s({"headers":{"Authorization":"private"}})
        ] do
      assert %{auth?: false, message: "Pi prompt failed"} = PromptError.from_reason(value)
    end

    assert %{message: "from a map"} = PromptError.from_reason(%{"message" => " from a map "})
  end

  test "messages are capped at 4,000 characters, after classification" do
    long = String.duplicate("x", 8_000)
    assert %{message: message} = PromptError.from_reason(long)
    assert message == String.duplicate("x", 4_000) <> "..."

    assert %{auth?: true, message: capped} =
             PromptError.from_reason(String.duplicate("y", 5_000) <> " invalid API key")

    refute capped =~ "invalid"
  end

  test "retry counts are appended to the message" do
    error = PromptError.from_reason("Provider unavailable")

    assert %{message: "Provider unavailable (after 3 retries)"} =
             PromptError.with_retries(error, 3)

    assert %{message: "Provider unavailable (after 1 retry)"} =
             PromptError.with_retries(error, 1)

    for attempt <- [0, -1, nil, "3", 2.5],
        do: assert(PromptError.with_retries(error, attempt) == error)
  end
end
