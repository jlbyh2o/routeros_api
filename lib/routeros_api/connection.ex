defmodule RouterosApi.Connection do
  @moduledoc """
  GenServer that manages a connection to a MikroTik RouterOS device.

  Handles:
  - TCP or TLS connection establishment
  - Authentication
  - Command execution with a timeout
  - Reconnection after the connection is lost

  ## Configuration

  See `RouterosApi.Config` for all options. The most common are:

  - `:host` - Router hostname or IP address (required)
  - `:port` - Port number (optional, defaults to 8728 for plain, 8729 for TLS)
  - `:username` - RouterOS username (required)
  - `:password` - RouterOS password (required)
  - `:ssl` - Boolean, use TLS connection (optional, auto-detected from port)
  - `:ssl_opts` - SSL options (optional, e.g., `[verify: :verify_peer]`)
  - `:timeout` - Connect and login timeout in milliseconds (default: 5000)
  - `:command_timeout` - Command timeout in milliseconds (default: 30000)
  - `:coerce` - Convert known boolean properties to booleans (default: `true`)

  ## Connection loss

  If the socket fails during a command (timeout, router reboot, network
  drop) the command returns `{:error, %RouterosApi.Error{type: :timeout | :closed}}`,
  the socket is closed, and the next command reconnects. A command is never
  retried automatically, because it may already have run on the router.

  Before sending a command, the connection checks whether the router has
  already closed the idle socket and reconnects first if so. Commands are
  not sent on a socket known to be dead.

  ## Example

      config = %{
        host: "192.168.88.1",
        port: 8728,
        username: "admin",
        password: "password"
      }

      {:ok, pid} = RouterosApi.Connection.start_link(config)
      {:ok, result} = RouterosApi.Connection.command(pid, ["/interface/print"])
  """

  use GenServer

  alias RouterosApi.{Config, Error, Protocol, Response, Transport}

  @connection_event [:routeros_api, :connection]

  defstruct [:config, :socket]

  @type t :: %__MODULE__{
          config: Config.t(),
          socket: Protocol.socket() | nil
        }

  ## Client API

  @doc """
  Starts a connection GenServer linked to the caller.

  By default the connection is established and authenticated before this
  function returns, and a failure is returned as `{:error, %RouterosApi.Error{}}`
  without crashing the caller.

  ## Options

  - `:connect` - `:sync` (default) connects before returning. `:async`
    returns immediately and connects in the background; a failed connection
    is retried on the next command. `RouterosApi.Pool` uses `:async` so the
    pool starts even when the router is unreachable.
  """
  @spec start_link(map() | keyword() | Config.t(), keyword()) ::
          {:ok, pid()} | {:error, Error.t()}
  def start_link(config, opts \\ []) do
    config = Config.new(config)

    case Keyword.get(opts, :connect, :sync) do
      :sync -> start_connected(config)
      :async -> GenServer.start_link(__MODULE__, {config, :async})
    end
  end

  # Connect in the caller, then hand the socket to the new process. This lets
  # start_link return {:error, reason} without the linked caller receiving
  # an exit signal.
  defp start_connected(config) do
    with {:ok, socket} <- Transport.connect(config, @connection_event) do
      {:ok, pid} = GenServer.start_link(__MODULE__, {config, :handoff})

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
  Executes a command on the router.

  Returns `{:ok, result}` or `{:error, %RouterosApi.Error{}}`.

  ## Options

  - `:timeout` - Overrides the configured `:command_timeout` for this call
  - `:coerce` - Overrides the configured `:coerce` for this call

  ## Examples

      {:ok, interfaces} = RouterosApi.Connection.command(conn, ["/interface/print"])
  """
  @spec command(GenServer.server(), [String.t()], keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def command(server, words, opts \\ []) when is_list(words) do
    # The server enforces its own connect and command deadlines and always
    # replies, so the call itself does not time out.
    GenServer.call(server, {:command, words, Keyword.take(opts, [:timeout, :coerce])}, :infinity)
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal, :shutdown] ->
      {:error, Error.new(:closed, "Connection process is not running", %{reason: reason})}

    :exit, {{:shutdown, _} = reason, {GenServer, :call, _}} ->
      {:error, Error.new(:closed, "Connection process is not running", %{reason: reason})}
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
  def init({config, :handoff}) do
    {:ok, %__MODULE__{config: config}}
  end

  def init({config, :async}) do
    {:ok, %__MODULE__{config: config}, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case Transport.connect(state.config, @connection_event) do
      {:ok, socket} -> {:noreply, %{state | socket: socket}}
      {:error, _error} -> {:noreply, state}
    end
  end

  @impl true
  def handle_call({:handoff, socket}, _from, state) do
    {:reply, :ok, %{state | socket: socket}}
  end

  def handle_call({:command, words, opts}, _from, state) do
    timeout = Keyword.get(opts, :timeout) || state.config.command_timeout
    coerce = Keyword.get(opts, :coerce, state.config.coerce)
    start_time = System.monotonic_time()

    metadata = %{
      command: List.first(words),
      host: state.config.host,
      port: state.config.port
    }

    :telemetry.execute(
      [:routeros_api, :command, :start],
      %{system_time: System.system_time()},
      metadata
    )

    {result, state} = run_command(words, timeout, coerce, state)
    duration = System.monotonic_time() - start_time

    case result do
      {:ok, data} ->
        :telemetry.execute(
          [:routeros_api, :command, :stop],
          %{duration: duration, result_count: length(data)},
          metadata
        )

      {:error, error} ->
        :telemetry.execute(
          [:routeros_api, :command, :exception],
          %{duration: duration},
          Map.put(metadata, :reason, error)
        )
    end

    {:reply, result, state}
  end

  @impl true
  def terminate(_reason, state) do
    _ = close(state)
    :ok
  end

  ## Private Functions

  defp run_command(words, timeout, coerce, state) do
    case ensure_connected(state) do
      {:ok, state} -> after_execute(execute(state.socket, words, timeout, coerce), state)
      {:error, error, state} -> {{:error, error}, state}
    end
  end

  defp after_execute({:ok, _data} = result, state), do: {result, state}
  # A trap leaves the connection usable.
  defp after_execute({:error, %Error{type: :trap}} = result, state), do: {result, state}
  # After !fatal the router closes the connection.
  defp after_execute({:error, %Error{type: :fatal}} = result, state), do: {result, close(state)}

  # Socket failure: the protocol stream is in an unknown state.
  defp after_execute({:error, reason}, state),
    do: {{:error, Transport.socket_error(reason)}, close(state)}

  defp ensure_connected(%{socket: nil} = state) do
    case Transport.connect(state.config, @connection_event) do
      {:ok, socket} -> {:ok, %{state | socket: socket}}
      {:error, error} -> {:error, error, state}
    end
  end

  defp ensure_connected(state) do
    case Protocol.check_idle(state.socket) do
      :ok -> {:ok, state}
      {:error, _stale} -> ensure_connected(close(state))
    end
  end

  defp execute(socket, words, timeout, coerce) do
    with :ok <- Protocol.write_sentence(socket, words),
         {:ok, sentences} <- Protocol.read_block(socket, timeout) do
      Response.parse(sentences, coerce: coerce)
    end
  end

  defp close(%{socket: nil} = state), do: state

  defp close(state) do
    _ = Protocol.close_socket(state.socket)
    %{state | socket: nil}
  end
end
