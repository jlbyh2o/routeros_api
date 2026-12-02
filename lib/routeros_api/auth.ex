defmodule RouterosApi.Auth do
  @moduledoc """
  Authentication for the MikroTik RouterOS API.

  ## Authentication Flow

  1. Send `/login =name=<user> =password=<password>`
  2. RouterOS 6.43 and later reply `!done` (success) or `!trap` (failure)
  3. Older RouterOS versions ignore the password and reply
     `!done =ret=<hex challenge>`. The client then sends
     `/login =name=<user> =response=00<md5(0x00 + password + challenge)>`
     and expects `!done`.

  The password is sent in plain text in step 1, so use TLS (port 8729) on
  untrusted networks.

  ## Example

      {:ok, socket} = :gen_tcp.connect(~c"192.168.88.1", 8728, [:binary, active: false])
      :ok = RouterosApi.Auth.login(socket, "admin", "password")
  """

  alias RouterosApi.Protocol

  @type login_error ::
          {:auth_failed, String.t()} | :unknown_login_response | :invalid_challenge | term()

  @doc """
  Performs login authentication on the given socket.

  Handles both the RouterOS 6.43+ login and the older challenge-response
  login. `timeout` bounds the whole exchange.

  Returns `:ok` on success or `{:error, reason}` on failure, where a rejected
  login is `{:error, {:auth_failed, message}}`.
  """
  @spec login(Protocol.socket(), String.t(), String.t(), timeout()) ::
          :ok | {:error, login_error()}
  def login(socket, username, password, timeout \\ :infinity) do
    deadline = Protocol.deadline(timeout)

    with {:ok, sentences} <- request(socket, plain_login(username, password), deadline) do
      case login_result(sentences) do
        {:challenge, challenge} ->
          md5_response(socket, username, password, challenge, deadline)

        result ->
          result
      end
    end
  end

  @doc """
  Login using plain text password (RouterOS 6.43+).

  Returns `{:error, :challenge_required}` if the router asks for the legacy
  challenge-response login instead.
  """
  @spec login_plain(Protocol.socket(), String.t(), String.t(), timeout()) ::
          :ok | {:error, login_error() | :challenge_required}
  def login_plain(socket, username, password, timeout \\ :infinity) do
    with {:ok, sentences} <-
           request(socket, plain_login(username, password), Protocol.deadline(timeout)) do
      case login_result(sentences) do
        {:challenge, _} -> {:error, :challenge_required}
        result -> result
      end
    end
  end

  @doc """
  Login using MD5 challenge-response (RouterOS before 6.43).
  """
  @spec login_md5(Protocol.socket(), String.t(), String.t(), timeout()) ::
          :ok | {:error, login_error()}
  def login_md5(socket, username, password, timeout \\ :infinity) do
    deadline = Protocol.deadline(timeout)

    with {:ok, sentences} <- request(socket, ["/login"], deadline),
         {:ok, challenge} <- extract_salt(sentences) do
      md5_response(socket, username, password, challenge, deadline)
    end
  end

  defp md5_response(socket, username, password, challenge, deadline) do
    with {:ok, hash} <- safe_hash(password, challenge),
         {:ok, sentences} <-
           request(socket, ["/login", "=name=#{username}", "=response=00#{hash}"], deadline) do
      case login_result(sentences) do
        {:challenge, _} -> {:error, :unknown_login_response}
        result -> result
      end
    end
  end

  defp plain_login(username, password) do
    ["/login", "=name=#{username}", "=password=#{password}"]
  end

  defp request(socket, sentence, deadline) do
    with :ok <- Protocol.write_sentence(socket, sentence) do
      Protocol.read_block(socket, Protocol.remaining(deadline))
    end
  end

  # Interprets a login reply block.
  defp login_result(sentences) do
    final = List.last(sentences) || []

    cond do
      trap = Enum.find(sentences, &("!trap" in &1)) ->
        {:error, {:auth_failed, message(trap, "Authentication failed")}}

      "!fatal" in final ->
        {:error, {:auth_failed, message(final, "Authentication failed")}}

      "!done" in final ->
        case Enum.find_value(final, &ret_value/1) do
          nil -> :ok
          challenge -> {:challenge, challenge}
        end

      true ->
        {:error, :unknown_login_response}
    end
  end

  defp ret_value("=ret=" <> value), do: value
  defp ret_value(_), do: nil

  # `!trap` carries `=message=...`; `!fatal` carries the reason as a bare word.
  defp message(sentence, default) do
    Enum.find_value(sentence, fn
      "=message=" <> msg -> msg
      _ -> nil
    end) || Enum.find(sentence, default, &(not String.starts_with?(&1, ["!", "="])))
  end

  defp safe_hash(password, challenge) do
    {:ok, calculate_hash(password, challenge)}
  rescue
    ArgumentError -> {:error, :invalid_challenge}
  end

  @doc """
  Extracts the salt from the login response.

  The salt is returned in the format `=ret=<hex_salt>`.
  """
  @spec extract_salt([[String.t()]]) :: {:ok, String.t()} | {:error, term()}
  def extract_salt(sentences) do
    case Enum.find(sentences, &("!done" in &1)) do
      nil -> {:error, :no_done_response}
      sentence -> {:ok, Enum.find_value(sentence, "", &ret_value/1)}
    end
  end

  @doc """
  Calculates the MD5 hash for authentication.

  The hash is calculated as: `md5(0x00 + password + hex_to_binary(salt))`
  and returned as a lowercase hex string. Raises `ArgumentError` if `salt` is
  not valid hex.
  """
  @spec calculate_hash(String.t(), String.t()) :: String.t()
  def calculate_hash(password, salt) do
    salt_binary = Base.decode16!(salt, case: :mixed)

    :md5
    |> :crypto.hash(<<0>> <> password <> salt_binary)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Sends the login credentials to the router.
  """
  @spec send_login_credentials(Protocol.socket(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def send_login_credentials(socket, username, hash) do
    Protocol.write_sentence(socket, ["/login", "=name=#{username}", "=response=00#{hash}"])
  end
end
