defmodule Arbor.ACP.Adapters.Pi.PromptError do
  @moduledoc false

  # Classifies the reason Pi gives for a refused prompt or a failed turn, the
  # way pi-acp's `toPromptError` does (`src/acp/prompt-error.ts`): the
  # client gets the provider's own message, with a JSON body such as
  # `429 {"error":{"message":"rate limited"}}` reduced to `429: rate limited`
  # and the text capped at 4,000 characters. Only narrow patterns (401,
  # "unauthorized", "authentication failed", an invalid, expired or missing
  # API key, token or credentials) make it an authentication failure; quota,
  # billing, 403/forbidden, permission and configuration errors stay
  # ordinary failures, since logging in again does not fix them.
  #
  # Pure: the root adapter turns the result into a JSON-RPC error, adding the
  # auth methods to an authentication failure.

  @fallback "Pi prompt failed"
  @max_length 4_000

  @typedoc "A classified failure: the message for the client, and whether it asks for login."
  @type t :: %{auth?: boolean(), message: String.t()}

  @doc """
  Classifies a reason: a string, a map with a `"message"`, or anything else,
  which gets the generic fallback.
  """
  @spec from_reason(term()) :: t()
  def from_reason(reason) do
    message = reason |> message_of() |> Kernel.||(@fallback) |> unwrap_json()
    %{auth?: auth_failure?(message), message: cap(message)}
  end

  @doc """
  Appends how many automatic retries Pi made before giving up, as in
  `overloaded (after 3 retries)`. A missing or non-positive count adds nothing.
  """
  @spec with_retries(t(), term()) :: t()
  def with_retries(error, attempt) when is_integer(attempt) and attempt > 0 do
    noun = if attempt == 1, do: "retry", else: "retries"
    %{error | message: "#{error.message} (after #{attempt} #{noun})"}
  end

  def with_retries(error, _attempt), do: error

  @doc "True when the text reads as a missing or rejected credential."
  @spec auth_failure?(term()) :: boolean()
  def auth_failure?(message) when is_binary(message),
    do: Enum.any?(auth_patterns(), &Regex.match?(&1, message))

  def auth_failure?(_message), do: false

  defp auth_patterns do
    [
      ~r/\b401\b|\bunauthorized\b|\bauthentication(?:_error|\s+(?:failed|required))\b/i,
      ~r/\b(?:invalid|incorrect|expired|missing|revoked)\s+(?:api[ _-]?key|(?:(?:authentication|access|refresh|auth)\s+)?token|credentials?)\b/i,
      ~r/\b(?:api[ _-]?key|token|credentials?)\s+(?:(?:is|has|was)\s+)?(?:invalid|incorrect|expired|missing|revoked|required|not (?:valid|found|configured|set|provided))\b/i,
      ~r/\bno\s+(?:api[ _-]?key|credentials?)\b/i
    ]
  end

  # A provider error that is a status and a JSON body keeps the status and
  # the body's message, never the rest of the body (it can carry headers).
  defp unwrap_json(message) do
    case Regex.named_captures(~r/\A(?:(?<status>\d{3}):?\s+)?(?<body>\{.*\})\z/s, message) do
      %{"status" => status, "body" => body} ->
        case Jason.decode(body) do
          {:ok, parsed} ->
            nested = if is_map(parsed), do: Map.get(parsed, "error")
            text = message_of(nested) || message_of(parsed) || @fallback
            if status == "", do: text, else: "#{status}: #{text}"

          {:error, _reason} ->
            message
        end

      nil ->
        message
    end
  end

  defp message_of(value) when is_binary(value), do: blank_to_nil(String.trim(value))

  defp message_of(%{"message" => value}) when is_binary(value),
    do: blank_to_nil(String.trim(value))

  defp message_of(_value), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp cap(message) do
    if String.length(message) > @max_length,
      do: String.slice(message, 0, @max_length) <> "...",
      else: message
  end
end
