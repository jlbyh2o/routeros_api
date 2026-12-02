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
      # {:stream_error, ref, %RouterosApi.Error{}}

      :ok = RouterosApi.StreamConnection.cancel_stream(conn, ref)

  ## Cancellation

  `cancel_stream/2` blocks until the router confirms the cancellation, so the
  connection is ready for the next stream when it returns. No
  `{:stream_done, ref}` or `{:stream_error, ref, _}` message is sent for a
  cancelled stream; `{:stream_data, ref, _}` messages sent before the cancel
  may still be in the caller's mailbox.

  If the process that started the stream exits, the stream is cancelled.

  ## Connection loss

  If the socket closes or fails, the owner of an active stream receives
  `{:stream_error, ref, %RouterosApi.Error{type: :closed}}` and the
  connection process stops with reason `:normal`.
  """

  use GenServer

  alias RouterosApi.{Config, Error, Protocol, Response, Transport}
  alias RouterosApi.Protocol.Streaming

  @connect_event [:routeros_api, :stream, :connect]

  defstruct [
    :config,
    :socket,
    :owner,
    :owner_monitor,
    :stream_ref,
    :tag,
    :cancel_from,
    :cancel_timer,
    :start_time,
    coerce: true,
    buffer: <<>>,
    status: :idle,
    data_count: 0
  ]

  @type t :: %__MODULE__{
          config: Config.t(),
          socket: Protocol.socket() | nil,
          owner: pid() | nil,
          owner_monitor: reference() | nil,
          stream_ref: reference() | nil,
          tag: String.t() | nil,
          cancel_from: GenServer.from() | nil,
          cancel_timer: reference() | nil,
          start_time: integer() | nil,
          coerce: boolean(),
          buffer: binary(),
          status: :idle | :streaming | :cancelling,
          data_count: non_neg_integer()
        }

  ## Client API

  @doc """
  Starts a StreamConnection GenServer linked to the caller.

  Connects and logs in before returning. A failure is returned as
  `{:error, %RouterosApi.Error{}}` without crashing the caller.

  ## Options

  See `RouterosApi.Config`. `:timeout` also bounds how long `cancel_stream/2`
  waits for the router to confirm a cancellation.
  """
  @spec start_link(map() | keyword() | Config.t()) :: {:ok, pid()} | {:error, Error.t()}
  def start_link(config) do
    config = Config.new(config)

    with {:ok, socket} <- Transport.connect(config, @connect_event) do
      {:ok, pid} = GenServer.start_link(__MODULE__, config)

      case Transport.controlling_process(socket, pid) do
        :ok ->
          :ok = GenServer.call(pid, {:handoff, socket})
          {:ok, pid}

        {:error, reason} ->
          _ = Protocol.close_socket(socket)
          GenServer.stop(pid)
          {:error, Transport.socket_error(reason)}
      end
    end
  end

  @doc """
  Starts a streaming command.

  The calling process will receive messages:
  - `{:stream_data, ref, map}` - Data from the stream
  - `{:stream_done, ref}` - Stream completed normally
  - `{:stream_error, ref, error}` - Stream error

  Returns `{:ok, reference}` or `{:error, reason}`.

  ## Options

  - `:coerce` - Overrides the configured `:coerce` for this stream
  """
  @spec start_stream(GenServer.server(), [String.t()], keyword()) ::
          {:ok, reference()} | {:error, term()}
  def start_stream(server, words, opts \\ []) when is_list(words) do
    GenServer.call(server, {:start_stream, words, opts, self()})
  end

  @doc """
  Cancels an active stream and waits for the router to confirm.
  """
  @spec cancel_stream(GenServer.server(), reference()) :: :ok | {:error, term()}
  def cancel_stream(server, ref) do
    GenServer.call(server, {:cancel_stream, ref})
  end

  @doc """
  Stops the connection. Returns `:ok` if it is already stopped.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    GenServer.stop(server, :normal)
  catch
    :exit, :noproc -> :ok
    :exit, {:noproc, _} -> :ok
  end

  ## Server Callbacks

  @impl true
  def init(%Config{} = config) do
    {:ok, %__MODULE__{config: config}}
  end

  @impl true
  def handle_call({:handoff, socket}, _from, state) do
    # Stay in active-once mode for the life of the connection so a closed
    # socket is noticed even while idle.
    :ok = Protocol.set_active_once(socket)
    {:reply, :ok, %{state | socket: socket}}
  end

  def handle_call({:start_stream, words, opts, owner}, _from, %{status: :idle} = state) do
    tag = Streaming.generate_tag()
    ref = make_ref()

    metadata = %{host: state.config.host, command: List.first(words), tag: tag}

    :telemetry.execute(
      [:routeros_api, :stream, :start],
      %{system_time: System.system_time()},
      metadata
    )

    case Protocol.write_sentence(state.socket, Streaming.add_tag(words, tag)) do
      :ok ->
        state = %{
          state
          | owner: owner,
            owner_monitor: Process.monitor(owner),
            stream_ref: ref,
            tag: tag,
            status: :streaming,
            data_count: 0,
            coerce: Keyword.get(opts, :coerce, state.config.coerce),
            start_time: System.monotonic_time()
        }

        {:reply, {:ok, ref}, state}

      {:error, reason} ->
        {:reply, {:error, Transport.socket_error(reason)}, state}
    end
  end

  def handle_call({:start_stream, _words, _opts, _owner}, _from, state) do
    {:reply, {:error, Error.new(:stream_error, "Stream already active")}, state}
  end

  def handle_call({:cancel_stream, ref}, from, %{stream_ref: ref, status: :streaming} = state) do
    case send_cancel(state) do
      {:ok, state} -> {:noreply, %{state | cancel_from: from}}
      {:error, error} -> {:reply, {:error, error}, state}
    end
  end

  def handle_call({:cancel_stream, _ref}, _from, state) do
    {:reply, {:error, Error.new(:stream_error, "No matching stream to cancel")}, state}
  end

  @impl true
  def handle_info({tag, socket, data}, %{socket: socket} = state) when tag in [:tcp, :ssl] do
    {sentences, rest} = Streaming.parse_partial(state.buffer <> data)
    state = %{state | buffer: rest}

    case Enum.reduce_while(sentences, {:cont, state}, fn sentence, {:cont, acc} ->
           process_sentence(sentence, acc)
         end) do
      {:cont, state} ->
        :ok = Protocol.set_active_once(socket)
        {:noreply, state}

      {:stop, state} ->
        {:stop, :normal, state}
    end
  end

  def handle_info({tag, socket}, %{socket: socket} = state)
      when tag in [:tcp_closed, :ssl_closed] do
    {:stop, :normal, fail_stream(Error.new(:closed, "Connection closed"), state)}
  end

  def handle_info({tag, socket, reason}, %{socket: socket} = state)
      when tag in [:tcp_error, :ssl_error] do
    {:stop, :normal, fail_stream(Transport.socket_error(reason), state)}
  end

  # The stream owner exited: cancel the stream on the router.
  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{owner_monitor: mon} = state) do
    state = %{state | owner: nil, owner_monitor: nil}

    case state.status do
      :streaming ->
        case send_cancel(state) do
          {:ok, state} -> {:noreply, state}
          {:error, _} -> {:stop, :normal, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  # The router did not confirm the cancellation in time; give up on this
  # connection rather than risk mixing its output into the next stream.
  def handle_info({:cancel_timeout, tag}, %{tag: tag, status: :cancelling} = state) do
    if state.cancel_from do
      GenServer.reply(state.cancel_from, {:error, Error.new(:timeout, "Cancel not confirmed")})
    end

    {:stop, :normal, finish(state, :cancelled)}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %{socket: nil}), do: :ok

  def terminate(_reason, state) do
    _ = Protocol.close_socket(state.socket)
    :ok
  end

  ## Private Functions

  defp send_cancel(state) do
    cancel_words = Streaming.add_tag(Streaming.cancel_command(state.tag), state.tag <> "-cancel")

    case Protocol.write_sentence(state.socket, cancel_words) do
      :ok ->
        timer = Process.send_after(self(), {:cancel_timeout, state.tag}, cancel_timeout(state))
        {:ok, %{state | status: :cancelling, cancel_timer: timer}}

      {:error, reason} ->
        {:error, Transport.socket_error(reason)}
    end
  end

  defp cancel_timeout(%{config: %{timeout: :infinity}}), do: 5_000
  defp cancel_timeout(%{config: %{timeout: timeout}}), do: timeout

  # `!fatal` is never tagged and means the router is closing the connection.
  defp process_sentence(tagged_words, state) do
    status = Streaming.sentence_status(tagged_words)
    words = Enum.map(tagged_words, fn {_status, word} -> word end)

    cond do
      status == :fatal ->
        {:error, error} = Response.parse([words])
        {:halt, {:stop, fail_stream(error, state)}}

      state.tag != nil and Streaming.extract_tag(tagged_words) == state.tag ->
        {:cont, {:cont, handle_stream_sentence(status, words, state)}}

      true ->
        # Replies for a previous stream or for a /cancel command.
        {:cont, {:cont, state}}
    end
  end

  defp handle_stream_sentence(:re, words, %{status: :streaming} = state) do
    send(
      state.owner,
      {:stream_data, state.stream_ref, Response.parse_sentence(words, coerce: state.coerce)}
    )

    %{state | data_count: state.data_count + 1}
  end

  defp handle_stream_sentence(:trap, words, %{status: :streaming} = state) do
    {:error, error} = Response.parse([words])
    fail_stream(error, state)
  end

  defp handle_stream_sentence(:done, _words, %{status: :streaming} = state) do
    send(state.owner, {:stream_done, state.stream_ref})
    finish(state, :completed)
  end

  defp handle_stream_sentence(:done, _words, %{status: :cancelling} = state) do
    if state.cancel_from, do: GenServer.reply(state.cancel_from, :ok)
    finish(state, :cancelled)
  end

  # Data and the "interrupted" trap that arrive while cancelling are dropped.
  defp handle_stream_sentence(_status, _words, state), do: state

  defp fail_stream(_error, %{status: :idle} = state), do: state

  defp fail_stream(error, state) do
    if state.owner, do: send(state.owner, {:stream_error, state.stream_ref, error})
    if state.cancel_from, do: GenServer.reply(state.cancel_from, {:error, error})
    finish(state, :error)
  end

  defp finish(state, reason) do
    emit_stream_stop(state, reason)
    _ = state.owner_monitor && Process.demonitor(state.owner_monitor, [:flush])
    _ = state.cancel_timer && Process.cancel_timer(state.cancel_timer)

    %{
      state
      | owner: nil,
        owner_monitor: nil,
        stream_ref: nil,
        tag: nil,
        cancel_from: nil,
        cancel_timer: nil,
        start_time: nil,
        status: :idle,
        data_count: 0
    }
  end

  defp emit_stream_stop(state, reason) do
    duration =
      if state.start_time, do: System.monotonic_time() - state.start_time, else: 0

    :telemetry.execute(
      [:routeros_api, :stream, :stop],
      %{duration: duration, data_count: state.data_count},
      %{host: state.config.host, tag: state.tag, reason: reason}
    )
  end
end
