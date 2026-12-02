defmodule RouterosApi.Protocol do
  @moduledoc """
  Binary protocol implementation for MikroTik RouterOS API.

  The protocol uses length-encoded words and sentences:
  - Words are length-prefixed strings
  - Sentences are lists of words terminated by an empty word
  - Blocks are lists of sentences

  ## Length Encoding

  Lengths are encoded as follows:
  - `< 0x80` (128): 1 byte
  - `< 0x4000` (16384): 2 bytes, first byte OR with 0x80
  - `< 0x200000` (2097152): 3 bytes, first byte OR with 0xC0
  - `< 0x10000000` (268435456): 4 bytes, first byte OR with 0xE0
  - `< 0x100000000`: 5 bytes, first byte `0xF0`

  ## Timeouts

  The read functions accept a timeout in milliseconds (or `:infinity`). The
  timeout is a deadline for the whole operation, not for each individual
  `recv`, so `read_block/2` returns `{:error, :timeout}` once the total time
  is exceeded even if the router keeps trickling data.
  """

  import Bitwise

  @eof ""

  @type socket :: :gen_tcp.socket() | :ssl.sslsocket()
  @typedoc "A monotonic deadline in milliseconds, or `:infinity`."
  @type deadline :: integer() | :infinity

  @doc """
  Encodes a length value according to RouterOS API protocol.

  ## Examples

      iex> RouterosApi.Protocol.encode_length(5)
      <<5>>

      iex> RouterosApi.Protocol.encode_length(200)
      <<0x80, 200>>
  """
  @spec encode_length(non_neg_integer()) :: binary()
  def encode_length(len) when len < 0x80 do
    <<len>>
  end

  def encode_length(len) when len < 0x4000 do
    <<0x80 ||| len >>> 8, len &&& 0xFF>>
  end

  def encode_length(len) when len < 0x200000 do
    <<0xC0 ||| len >>> 16, len >>> 8 &&& 0xFF, len &&& 0xFF>>
  end

  def encode_length(len) when len < 0x10000000 do
    <<0xE0 ||| len >>> 24, len >>> 16 &&& 0xFF, len >>> 8 &&& 0xFF, len &&& 0xFF>>
  end

  def encode_length(len) when len < 0x100000000 do
    <<0xF0, len::32>>
  end

  @doc """
  Encodes a word (length prefix followed by the bytes).
  """
  @spec encode_word(String.t()) :: iodata()
  def encode_word(word) when is_binary(word) do
    [encode_length(byte_size(word)), word]
  end

  @doc """
  Encodes a sentence: each word followed by the terminating empty word.
  """
  @spec encode_sentence([String.t()]) :: iodata()
  def encode_sentence(words) when is_list(words) do
    [Enum.map(words, &encode_word/1), encode_length(0)]
  end

  @doc """
  Decodes a length value from a socket.

  Returns `{:ok, length}` or `{:error, reason}`.
  """
  @spec decode_length(socket(), timeout()) :: {:ok, non_neg_integer()} | {:error, term()}
  def decode_length(socket, timeout \\ :infinity) do
    do_decode_length(socket, deadline(timeout))
  end

  defp do_decode_length(socket, deadline) do
    case recv(socket, 1, deadline) do
      {:ok, <<first_byte>>} -> decode_length_bytes(socket, first_byte, deadline)
      {:error, reason} -> {:error, reason}
    end
  end

  # 1 byte length (0x00 - 0x7F)
  defp decode_length_bytes(_socket, byte, _deadline) when byte < 0x80 do
    {:ok, byte}
  end

  # 2 byte length (0x80 - 0xBF)
  defp decode_length_bytes(socket, byte, deadline) when byte < 0xC0 do
    with {:ok, <<rest::8>>} <- recv(socket, 1, deadline) do
      {:ok, (byte &&& 0x3F) <<< 8 ||| rest}
    end
  end

  # 3 byte length (0xC0 - 0xDF)
  defp decode_length_bytes(socket, byte, deadline) when byte < 0xE0 do
    with {:ok, <<rest::16>>} <- recv(socket, 2, deadline) do
      {:ok, (byte &&& 0x1F) <<< 16 ||| rest}
    end
  end

  # 4 byte length (0xE0 - 0xEF)
  defp decode_length_bytes(socket, byte, deadline) when byte < 0xF0 do
    with {:ok, <<rest::24>>} <- recv(socket, 3, deadline) do
      {:ok, (byte &&& 0x0F) <<< 24 ||| rest}
    end
  end

  # 5 byte length (0xF0)
  defp decode_length_bytes(socket, 0xF0, deadline) do
    with {:ok, <<rest::32>>} <- recv(socket, 4, deadline) do
      {:ok, rest}
    end
  end

  # 0xF1 - 0xFF are reserved control bytes
  defp decode_length_bytes(_socket, byte, _deadline) do
    {:error, {:invalid_length_prefix, byte}}
  end

  @doc """
  Writes a word to the socket.

  A word is a length-prefixed string.
  """
  @spec write_word(socket(), String.t()) :: :ok | {:error, term()}
  def write_word(socket, word) do
    socket_send(socket, encode_word(word))
  end

  @doc """
  Reads a word from the socket.

  Returns `{:ok, word}` or `{:error, reason}`.
  An empty word (`""`) indicates end of sentence.
  """
  @spec read_word(socket(), timeout()) :: {:ok, String.t()} | {:error, term()}
  def read_word(socket, timeout \\ :infinity) do
    do_read_word(socket, deadline(timeout))
  end

  defp do_read_word(socket, deadline) do
    case do_decode_length(socket, deadline) do
      {:ok, 0} -> {:ok, @eof}
      {:ok, len} -> recv(socket, len, deadline)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Writes a sentence to the socket.

  A sentence is a list of words terminated by an empty word. The whole
  sentence is sent with a single write.
  """
  @spec write_sentence(socket(), [String.t()]) :: :ok | {:error, term()}
  def write_sentence(socket, words) when is_list(words) do
    socket_send(socket, encode_sentence(words))
  end

  @doc """
  Reads a sentence from the socket.

  A sentence is a list of words terminated by an empty word.
  Returns `{:ok, {status, words}}` where status is one of:
  - `:done` - successful completion
  - `:trap` - error from RouterOS
  - `:fatal` - fatal error
  - `false` - more data follows

  ## Examples

      {:ok, {:done, ["!done", "=name=value"]}}
      {:ok, {:trap, ["!trap", "=message=no such item"]}}
  """
  @spec read_sentence(socket(), timeout()) ::
          {:ok, {:done | :trap | :fatal | false, [String.t()]}} | {:error, term()}
  def read_sentence(socket, timeout \\ :infinity) do
    do_read_sentence(socket, [], false, deadline(timeout))
  end

  defp do_read_sentence(socket, acc, status, deadline) do
    case do_read_word(socket, deadline) do
      {:ok, @eof} -> {:ok, {status, Enum.reverse(acc)}}
      {:ok, "!done"} -> do_read_sentence(socket, ["!done" | acc], :done, deadline)
      {:ok, "!trap"} -> do_read_sentence(socket, ["!trap" | acc], :trap, deadline)
      {:ok, "!fatal"} -> do_read_sentence(socket, ["!fatal" | acc], :fatal, deadline)
      {:ok, word} -> do_read_sentence(socket, [word | acc], status, deadline)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reads a block of sentences from the socket.

  A block consists of multiple sentences, ending with a `!done` or `!fatal`
  sentence. A `!trap` is followed by a `!done`, which is also consumed so the
  connection stays in sync for the next command.

  Returns `{:ok, sentences}` where sentences is a list of sentence lists.
  """
  @spec read_block(socket(), timeout()) :: {:ok, [[String.t()]]} | {:error, term()}
  def read_block(socket, timeout \\ :infinity) do
    do_read_block(socket, [], deadline(timeout))
  end

  defp do_read_block(socket, acc, deadline) do
    case do_read_sentence(socket, [], false, deadline) do
      {:ok, {status, sentence}} when status in [:done, :fatal] ->
        {:ok, Enum.reverse([sentence | acc])}

      {:ok, {_status, sentence}} ->
        do_read_block(socket, [sentence | acc], deadline)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Sends data to a socket (handles both TCP and SSL).
  """
  @spec socket_send(socket(), iodata()) :: :ok | {:error, term()}
  def socket_send(socket, data) when is_port(socket), do: :gen_tcp.send(socket, data)
  def socket_send(socket, data), do: :ssl.send(socket, data)

  @doc """
  Receives data from a socket (handles both TCP and SSL).
  """
  @spec socket_recv(socket(), non_neg_integer(), timeout()) :: {:ok, binary()} | {:error, term()}
  def socket_recv(socket, len, timeout \\ :infinity)

  def socket_recv(socket, len, timeout) when is_port(socket),
    do: :gen_tcp.recv(socket, len, timeout)

  def socket_recv(socket, len, timeout), do: :ssl.recv(socket, len, timeout)

  defp recv(socket, len, deadline), do: socket_recv(socket, len, remaining(deadline))

  @doc """
  Checks a passive socket for problems without blocking.

  Returns `:ok` if the socket is open and has no unread data. Returns
  `{:error, :closed}` (or another reason) if the peer has closed the
  connection, and `{:error, :unexpected_data}` if unread bytes are waiting,
  which means the connection is out of sync.
  """
  @spec check_idle(socket()) :: :ok | {:error, term()}
  def check_idle(socket) do
    case socket_recv(socket, 0, 0) do
      {:error, :timeout} -> :ok
      {:ok, _data} -> {:error, :unexpected_data}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Converts a timeout in milliseconds to a monotonic deadline.
  """
  @spec deadline(timeout()) :: deadline()
  def deadline(:infinity), do: :infinity
  def deadline(timeout) when is_integer(timeout), do: now() + timeout

  @doc """
  Milliseconds left until `deadline` (never negative).
  """
  @spec remaining(deadline()) :: timeout()
  def remaining(:infinity), do: :infinity
  def remaining(deadline), do: max(deadline - now(), 0)

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  Sets socket to active-once mode for async message delivery.

  In this mode, the socket will send a single `{:tcp, socket, data}` or
  `{:ssl, socket, data}` message to the owning process, then return to
  passive mode. Call this again after handling each message.
  """
  @spec set_active_once(socket()) :: :ok | {:error, term()}
  def set_active_once(socket) when is_port(socket), do: :inet.setopts(socket, active: :once)
  def set_active_once(socket), do: :ssl.setopts(socket, active: :once)

  @doc """
  Closes a socket (handles both TCP and SSL).
  """
  @spec close_socket(socket()) :: :ok | {:error, term()}
  def close_socket(socket) when is_port(socket), do: :gen_tcp.close(socket)
  def close_socket(socket), do: :ssl.close(socket)
end
