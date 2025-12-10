defmodule RouterosApi.StreamConnection do
  @moduledoc """
  GenServer for streaming RouterOS commands that produce continuous output.

  Unlike regular connections, StreamConnection:
  - Uses async socket mode for continuous data reception
  - Cannot be pooled (dedicated to a single stream)
  - Supports stream cancellation
  - Emits data as it arrives rather than waiting for completion

  ## Example

      {:ok, conn} = RouterosApi.StreamConnection.start_link(%{
        host: "192.168.88.1",
        username: "admin",
        password: "password"
      })

      {:ok, ref} = RouterosApi.StreamConnection.start_stream(conn, [
        "/interface/monitor-traffic",
        "=interface=ether1"
      ])

      # Receive messages in the calling process:
      # {:stream_data, ref, %{"rx-bits-per-second" => "1234", ...}}
      # {:stream_done, ref}
      # {:stream_error, ref, error}

      RouterosApi.StreamConnection.cancel_stream(conn, ref)
  """

  use GenServer
  require Logger

  alias RouterosApi.{Auth, Error, Protocol, Response}
  alias RouterosApi.Protocol.Streaming

  @default_timeout 5000
  @default_plain_port 8728
  @default_tls_port 8729

  defstruct [
    :socket,
    :host,
    :port,
    :username,
    :password,
    :ssl,
    :ssl_opts,
    :timeout,
    :owner,
    :stream_ref,
    :tag,
    :buffer,
    :status,
    :data_count
  ]

  @type t :: %__MODULE__{
          socket: :gen_tcp.socket() | :ssl.sslsocket() | nil,
          host: String.t(),
          port: non_neg_integer(),
          username: String.t(),
          password: String.t(),
          ssl: boolean(),
          ssl_opts: keyword(),
          timeout: non_neg_integer(),
          owner: pid() | nil,
          stream_ref: reference() | nil,
          tag: String.t() | nil,
          buffer: binary(),
          status: :idle | :streaming | :cancelling,
          data_count: non_neg_integer()
        }

  ## Client API

  @doc """
  Starts a StreamConnection GenServer.

  ## Options

  - `:host` - Router hostname or IP address (required)
  - `:port` - Port number (optional, defaults to 8728 for plain, 8729 for TLS)
  - `:username` - RouterOS username (required)
  - `:password` - RouterOS password (required)
  - `:ssl` - Boolean, use TLS connection (optional, auto-detected from port)
  - `:ssl_opts` - SSL options (optional)
  - `:timeout` - Connection timeout in milliseconds (optional, default: 5000)
  """
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(config) when is_map(config) do
    GenServer.start_link(__MODULE__, config)
  end

  @doc """
  Starts a streaming command.

  The calling process will receive messages:
  - `{:stream_data, ref, map}` - Data from the stream
  - `{:stream_done, ref}` - Stream completed normally
  - `{:stream_error, ref, error}` - Stream error

  Returns `{:ok, reference}` or `{:error, reason}`.
  """
  @spec start_stream(GenServer.server(), [String.t()], keyword()) ::
          {:ok, reference()} | {:error, term()}
  def start_stream(server, words, opts \\ []) when is_list(words) do
    GenServer.call(server, {:start_stream, words, opts, self()})
  end

  @doc """
  Cancels an active stream.

  Sends a cancel command to RouterOS and stops the stream.
  """
  @spec cancel_stream(GenServer.server(), reference()) :: :ok | {:error, term()}
  def cancel_stream(server, ref) do
    GenServer.call(server, {:cancel_stream, ref})
  end

  @doc """
  Stops the connection.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    GenServer.stop(server, :normal)
  end

  ## Server Callbacks

  @impl true
  def init(config) do
    state = parse_config(config)

    start_time = System.monotonic_time()

    metadata = %{
      host: state.host,
      port: state.port,
      ssl: state.ssl
    }

    :telemetry.execute(
      [:routeros_api, :stream, :connect, :start],
      %{system_time: System.system_time()},
      metadata
    )

    case connect_and_auth(state) do
      {:ok, socket} ->
        duration = System.monotonic_time() - start_time

        :telemetry.execute(
          [:routeros_api, :stream, :connect, :stop],
          %{duration: duration},
          metadata
        )

        {:ok, %{state | socket: socket, buffer: <<>>, status: :idle, data_count: 0}}

      {:error, reason} ->
        duration = System.monotonic_time() - start_time

        :telemetry.execute(
          [:routeros_api, :stream, :connect, :exception],
          %{duration: duration},
          Map.put(metadata, :reason, reason)
        )

        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:start_stream, words, _opts, owner}, _from, %{status: :idle} = state) do
    tag = Streaming.generate_tag()
    ref = make_ref()
    tagged_words = Streaming.add_tag(words, tag)

    start_time = System.monotonic_time()

    metadata = %{
      host: state.host,
      command: List.first(words),
      tag: tag
    }

    :telemetry.execute(
      [:routeros_api, :stream, :start],
      %{system_time: System.system_time()},
      metadata
    )

    case Protocol.write_sentence(state.socket, tagged_words) do
      :ok ->
        # Switch to active mode to receive async messages
        case Protocol.set_active_once(state.socket) do
          :ok ->
            new_state = %{
              state
              | owner: owner,
                stream_ref: ref,
                tag: tag,
                status: :streaming,
                buffer: <<>>,
                data_count: 0
            }

            # Store start time for duration tracking
            new_state = Map.put(new_state, :start_time, start_time)
            {:reply, {:ok, ref}, new_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:start_stream, _words, _opts, _owner}, _from, state) do
    {:reply, {:error, Error.new(:stream_error, "Stream already active")}, state}
  end

  def handle_call({:cancel_stream, ref}, _from, %{stream_ref: ref, status: :streaming} = state) do
    cancel_words = Streaming.cancel_command(state.tag)

    # We need to temporarily switch back to blocking mode to send cancel
    # But we'll stay in streaming mode to receive the final !done
    case Protocol.write_sentence(state.socket, cancel_words) do
      :ok ->
        {:reply, :ok, %{state | status: :cancelling}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:cancel_stream, _ref}, _from, state) do
    {:reply, {:error, Error.new(:stream_error, "No matching stream to cancel")}, state}
  end

  # Handle TCP data
  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    handle_socket_data(data, state)
  end

  # Handle SSL data
  def handle_info({:ssl, socket, data}, %{socket: socket} = state) do
    handle_socket_data(data, state)
  end

  # Handle TCP close
  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    handle_socket_closed(state)
  end

  # Handle SSL close
  def handle_info({:ssl_closed, socket}, %{socket: socket} = state) do
    handle_socket_closed(state)
  end

  # Handle TCP error
  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state) do
    handle_socket_error(reason, state)
  end

  # Handle SSL error
  def handle_info({:ssl_error, socket, reason}, %{socket: socket} = state) do
    handle_socket_error(reason, state)
  end

  @impl true
  def terminate(_reason, state) do
    if state.socket do
      Protocol.close_socket(state.socket)
    end

    :ok
  end

  ## Private Functions

  defp parse_config(config) do
    host = Map.fetch!(config, :host)
    username = Map.fetch!(config, :username)
    password = Map.fetch!(config, :password)

    port = Map.get(config, :port)
    ssl = Map.get(config, :ssl)
    ssl_opts = Map.get(config, :ssl_opts, [])
    timeout = Map.get(config, :timeout, @default_timeout)

    {port, ssl} =
      cond do
        port && ssl != nil -> {port, ssl}
        port == @default_tls_port -> {port, true}
        port -> {port, false}
        ssl == true -> {@default_tls_port, true}
        true -> {@default_plain_port, false}
      end

    %__MODULE__{
      host: host,
      port: port,
      username: username,
      password: password,
      ssl: ssl,
      ssl_opts: ssl_opts,
      timeout: timeout
    }
  end

  defp connect_and_auth(state) do
    with {:ok, socket} <- establish_connection(state),
         :ok <- Auth.login(socket, state.username, state.password) do
      {:ok, socket}
    else
      {:error, reason} ->
        {:error, Error.new(:connection_failed, "Failed to connect: #{inspect(reason)}")}
    end
  end

  defp establish_connection(%{ssl: true} = state) do
    host_charlist = String.to_charlist(state.host)

    opts = [
      :binary,
      {:active, false}
      | state.ssl_opts
    ]

    :ssl.connect(host_charlist, state.port, opts, state.timeout)
  end

  defp establish_connection(state) do
    host_charlist = String.to_charlist(state.host)

    opts = [
      :binary,
      {:active, false}
    ]

    :gen_tcp.connect(host_charlist, state.port, opts, state.timeout)
  end

  defp handle_socket_data(data, state) do
    buffer = state.buffer <> data
    {sentences, remaining} = Streaming.parse_partial(buffer)

    new_state = %{state | buffer: remaining}

    # Process each complete sentence
    {final_state, continue} =
      Enum.reduce_while(sentences, {new_state, true}, fn sentence, {acc_state, _} ->
        case process_sentence(sentence, acc_state) do
          {:continue, updated_state} ->
            {:cont, {updated_state, true}}

          {:done, updated_state} ->
            {:halt, {updated_state, false}}

          {:error, updated_state} ->
            {:halt, {updated_state, false}}
        end
      end)

    if continue do
      # Re-arm socket for more data
      Protocol.set_active_once(state.socket)
      {:noreply, final_state}
    else
      {:noreply, final_state}
    end
  end

  defp process_sentence(tagged_words, state) do
    status = Streaming.sentence_status(tagged_words)
    sentence_tag = Streaming.extract_tag(tagged_words)

    # Only process sentences matching our tag (or no tag for backward compat)
    if sentence_tag == nil or sentence_tag == state.tag do
      case status do
        :re ->
          # Data sentence - send to owner
          words = Enum.map(tagged_words, fn {_status, word} -> word end)
          data = Response.parse_sentence(words)
          send(state.owner, {:stream_data, state.stream_ref, data})

          updated_state = %{state | data_count: state.data_count + 1}
          {:continue, updated_state}

        :done ->
          # Stream complete
          emit_stream_stop(state, :completed)
          send(state.owner, {:stream_done, state.stream_ref})

          reset_state = %{
            state
            | owner: nil,
              stream_ref: nil,
              tag: nil,
              status: :idle,
              data_count: 0
          }

          {:done, reset_state}

        :trap ->
          # Error from RouterOS
          words = Enum.map(tagged_words, fn {_status, word} -> word end)
          message = extract_error_message(words)
          error = Error.new(:trap, message)

          emit_stream_stop(state, :error)
          send(state.owner, {:stream_error, state.stream_ref, error})

          reset_state = %{
            state
            | owner: nil,
              stream_ref: nil,
              tag: nil,
              status: :idle,
              data_count: 0
          }

          {:error, reset_state}

        :fatal ->
          # Fatal error
          words = Enum.map(tagged_words, fn {_status, word} -> word end)
          message = extract_error_message(words)
          error = Error.new(:fatal, message)

          emit_stream_stop(state, :error)
          send(state.owner, {:stream_error, state.stream_ref, error})

          reset_state = %{
            state
            | owner: nil,
              stream_ref: nil,
              tag: nil,
              status: :idle,
              data_count: 0
          }

          {:error, reset_state}

        nil ->
          # Unknown sentence type, ignore
          {:continue, state}
      end
    else
      # Sentence for different tag, ignore
      {:continue, state}
    end
  end

  defp handle_socket_closed(state) do
    if state.owner && state.stream_ref do
      error = Error.new(:closed, "Connection closed")
      emit_stream_stop(state, :error)
      send(state.owner, {:stream_error, state.stream_ref, error})
    end

    {:stop, :normal, state}
  end

  defp handle_socket_error(reason, state) do
    if state.owner && state.stream_ref do
      error = Error.new(:stream_error, "Socket error: #{inspect(reason)}")
      emit_stream_stop(state, :error)
      send(state.owner, {:stream_error, state.stream_ref, error})
    end

    {:stop, {:error, reason}, state}
  end

  defp extract_error_message(words) do
    Enum.find_value(words, "Unknown error", fn word ->
      case Response.parse_attribute(word) do
        {"message", msg} -> msg
        _ -> nil
      end
    end)
  end

  defp emit_stream_stop(state, reason) do
    duration =
      if Map.has_key?(state, :start_time) do
        System.monotonic_time() - state.start_time
      else
        0
      end

    :telemetry.execute(
      [:routeros_api, :stream, :stop],
      %{duration: duration, data_count: state.data_count},
      %{
        host: state.host,
        tag: state.tag,
        reason: reason
      }
    )
  end
end
