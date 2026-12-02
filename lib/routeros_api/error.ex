defmodule RouterosApi.Error do
  @moduledoc """
  Error struct for RouterOS API errors.

  ## Error Types

  - `:trap` - Error from RouterOS (e.g., invalid command, permission denied).
    The connection stays usable. `details` may contain `:category`.
  - `:fatal` - Fatal error from RouterOS (the router closes the connection)
  - `:timeout` - The router did not answer within the command timeout, or
    the pool had no free connection in time
  - `:closed` - The connection was lost while running a command
  - `:auth_failed` - The router rejected the username or password
  - `:connection_failed` - Failed to establish the connection. `details`
    contains the underlying `:reason`.
  - `:stream_cancelled` - Stream was cancelled
  - `:stream_error` - Error during stream processing
  """

  @type error_type ::
          :trap
          | :fatal
          | :timeout
          | :closed
          | :auth_failed
          | :connection_failed
          | :stream_cancelled
          | :stream_error

  @type t :: %__MODULE__{
          type: error_type(),
          message: String.t(),
          details: map()
        }

  defexception [:type, :message, details: %{}]

  @doc """
  Creates a new error struct.

  ## Examples

      iex> RouterosApi.Error.new(:trap, "no such item")
      %RouterosApi.Error{type: :trap, message: "no such item", details: %{}}

      iex> RouterosApi.Error.new(:timeout, "Connection timed out", %{timeout: 5000})
      %RouterosApi.Error{type: :timeout, message: "Connection timed out", details: %{timeout: 5000}}
  """
  @spec new(error_type(), String.t(), map()) :: t()
  def new(type, message, details \\ %{}) do
    %__MODULE__{
      type: type,
      message: message,
      details: details
    }
  end

  @doc """
  Implements the Exception behaviour message callback.
  """
  @impl true
  def message(%__MODULE__{type: type, message: msg}) do
    "RouterOS API Error (#{type}): #{msg}"
  end
end
