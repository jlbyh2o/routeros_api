defmodule RouterosApi.Transport do
  @moduledoc false
  # Socket setup shared by Connection and StreamConnection: connect, log in,
  # hand the socket to its owning process, and translate socket errors into
  # RouterosApi.Error structs.

  alias RouterosApi.{Auth, Config, Error, Protocol}

  @doc """
  Opens a socket and logs in, emitting `prefix ++ [:start | :stop | :exception]`
  telemetry events. The calling process owns the returned socket.
  """
  @spec connect(Config.t(), [atom()]) ::
          {:ok, :gen_tcp.socket() | :ssl.sslsocket()} | {:error, Error.t()}
  def connect(%Config{} = config, event_prefix) do
    metadata = %{host: config.host, port: config.port, ssl: config.ssl}
    start_time = System.monotonic_time()

    :telemetry.execute(event_prefix ++ [:start], %{system_time: System.system_time()}, metadata)

    case do_connect(config) do
      {:ok, socket} ->
        duration = System.monotonic_time() - start_time
        :telemetry.execute(event_prefix ++ [:stop], %{duration: duration}, metadata)
        {:ok, socket}

      {:error, error} ->
        duration = System.monotonic_time() - start_time

        :telemetry.execute(
          event_prefix ++ [:exception],
          %{duration: duration},
          Map.put(metadata, :reason, error)
        )

        {:error, error}
    end
  end

  defp do_connect(config) do
    deadline = Protocol.deadline(config.timeout)

    with {:ok, socket} <- open(config) do
      case Auth.login(socket, config.username, config.password, Protocol.remaining(deadline)) do
        :ok ->
          {:ok, socket}

        {:error, reason} ->
          _ = Protocol.close_socket(socket)
          {:error, login_error(reason)}
      end
    end
  end

  defp open(%Config{ssl: true} = config) do
    opts = [:binary, active: false] ++ config.ssl_opts

    case :ssl.connect(to_charlist(config.host), config.port, opts, config.timeout) do
      {:ok, socket} -> {:ok, socket}
      {:error, reason} -> {:error, connect_error(reason)}
    end
  end

  defp open(config) do
    case :gen_tcp.connect(
           to_charlist(config.host),
           config.port,
           [:binary, active: false],
           config.timeout
         ) do
      {:ok, socket} -> {:ok, socket}
      {:error, reason} -> {:error, connect_error(reason)}
    end
  end

  defp connect_error(reason) do
    Error.new(:connection_failed, "Failed to connect: #{format_reason(reason)}", %{reason: reason})
  end

  defp login_error({:auth_failed, message}), do: Error.new(:auth_failed, message)

  defp login_error(reason) do
    Error.new(:connection_failed, "Login failed: #{format_reason(reason)}", %{reason: reason})
  end

  @doc """
  Transfers socket ownership to `pid`.
  """
  @spec controlling_process(:gen_tcp.socket() | :ssl.sslsocket(), pid()) :: :ok | {:error, term()}
  def controlling_process(socket, pid) when is_port(socket),
    do: :gen_tcp.controlling_process(socket, pid)

  def controlling_process(socket, pid), do: :ssl.controlling_process(socket, pid)

  @doc """
  Translates a socket-level failure during a command into an `Error`.
  """
  @spec socket_error(term()) :: Error.t()
  def socket_error(%Error{} = error), do: error

  def socket_error(:timeout),
    do: Error.new(:timeout, "Timed out waiting for the router", %{reason: :timeout})

  def socket_error(reason),
    do: Error.new(:closed, "Connection lost: #{format_reason(reason)}", %{reason: reason})

  defp format_reason(reason) when is_atom(reason) do
    message = to_string(:inet.format_error(reason))

    if String.starts_with?(message, "unknown POSIX error"),
      do: inspect(reason),
      else: "#{message} (#{inspect(reason)})"
  end

  defp format_reason(reason), do: inspect(reason)
end
