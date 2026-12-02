defmodule RouterosApi.Pool do
  @moduledoc """
  Connection pool for RouterOS API connections using NimblePool.

  Provides efficient connection pooling for production use, allowing
  multiple concurrent requests to share a pool of connections.

  ## Usage

  Add to your application supervision tree:

      children = [
        {RouterosApi.Pool, [
          name: :my_router_pool,
          host: "192.168.88.1",
          username: "admin",
          password: "password",
          pool_size: 5
        ]}
      ]

  Then use the pool name with RouterosApi functions:

      {:ok, interfaces} = RouterosApi.command(:my_router_pool, ["/interface/print"])

  ## Configuration

  - `:name` - Pool name (required, must be an atom)
  - `:host` - Router hostname or IP (required)
  - `:port` - Port number (optional, default: 8728)
  - `:username` - RouterOS username (required)
  - `:password` - RouterOS password (required)
  - `:pool_size` - Number of connections in pool (optional, default: 5)
  - `:ssl` - Use TLS (optional, auto-detected from port)
  - `:ssl_opts` - SSL options (optional)
  - `:timeout` - Connect and login timeout (optional, default: 5000)
  - `:command_timeout` - Command timeout (optional, default: 30000)
  - `:coerce` - Convert known boolean properties to booleans (optional,
    default: `true`)

  ## Behavior

  The pool starts even if the router is unreachable. Each connection
  connects in the background and reconnects on the next command after a
  failure, so the pool recovers on its own when the router comes back.
  While the router is down, commands return
  `{:error, %RouterosApi.Error{type: :connection_failed}}`.
  """

  @behaviour NimblePool

  alias RouterosApi.{Config, Connection, Error}

  @default_pool_size 5
  @default_pool_timeout 5_000

  @doc """
  Returns a child specification for starting the pool under a supervisor.
  """
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5000
    }
  end

  @doc """
  Starts a connection pool.

  ## Options

  See module documentation for available options.

  ## Examples

      {:ok, _pid} = RouterosApi.Pool.start_link(
        name: :my_pool,
        host: "192.168.88.1",
        username: "admin",
        password: "password",
        pool_size: 10
      )
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    pool_size = Keyword.get(opts, :pool_size, @default_pool_size)

    # Validates required keys up front so a misconfigured pool fails at boot.
    config = opts |> Keyword.drop([:name, :pool_size]) |> Config.new()

    NimblePool.start_link(worker: {__MODULE__, config}, pool_size: pool_size, name: name)
  end

  @doc """
  Executes a command using a connection from the pool.

  ## Options

  - `:timeout` - Command timeout, overriding the configured `:command_timeout`
  - `:coerce` - Overrides the configured `:coerce` for this call
  - `:pool_timeout` - How long to wait for a free connection (default: 5000)

  Returns `{:error, %RouterosApi.Error{type: :timeout}}` if no connection
  becomes free within `:pool_timeout`.

  ## Examples

      {:ok, result} = RouterosApi.Pool.command(:my_pool, ["/interface/print"])
  """
  @spec command(atom(), [String.t()], keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def command(pool_name, words, opts \\ []) when is_atom(pool_name) and is_list(words) do
    start_time = System.monotonic_time()
    metadata = %{pool: pool_name, command: List.first(words)}
    pool_timeout = Keyword.get(opts, :pool_timeout, @default_pool_timeout)

    :telemetry.execute(
      [:routeros_api, :pool, :checkout],
      %{system_time: System.system_time()},
      metadata
    )

    try do
      NimblePool.checkout!(
        pool_name,
        :checkout,
        fn _from, conn -> {Connection.command(conn, words, opts), conn} end,
        pool_timeout
      )
    catch
      :exit, {:timeout, {NimblePool, :checkout, _}} ->
        {:error, Error.new(:timeout, "No pool connection available within #{pool_timeout}ms")}

      :exit, {reason, {NimblePool, :checkout, _}} when reason in [:noproc, :shutdown] ->
        {:error,
         Error.new(:closed, "Pool #{inspect(pool_name)} is not running", %{reason: reason})}
    after
      :telemetry.execute(
        [:routeros_api, :pool, :checkin],
        %{duration: System.monotonic_time() - start_time},
        metadata
      )
    end
  end

  ## NimblePool Callbacks

  @impl NimblePool
  def init_pool(config) do
    {:ok, config}
  end

  # Connections connect in the background and reconnect on demand, so
  # starting a worker never fails even if the router is unreachable.
  @impl NimblePool
  def init_worker(config) do
    {:ok, conn} = Connection.start_link(config, connect: :async)
    {:ok, conn, config}
  end

  @impl NimblePool
  def handle_checkout(:checkout, _from, conn, config) do
    if Process.alive?(conn) do
      {:ok, conn, conn, config}
    else
      {:ok, new_conn} = Connection.start_link(config, connect: :async)
      {:ok, new_conn, new_conn, config}
    end
  end

  @impl NimblePool
  def handle_checkin(conn, _from, _old_conn, config) do
    if Process.alive?(conn) do
      {:ok, conn, config}
    else
      {:remove, :dead, config}
    end
  end

  # The pool traps exits; replace an idle connection process that died.
  @impl NimblePool
  def handle_info({:EXIT, conn, _reason}, conn), do: {:remove, :dead}
  def handle_info(_message, conn), do: {:ok, conn}

  @impl NimblePool
  def terminate_worker(_reason, conn, config) do
    if Process.alive?(conn) do
      Connection.stop(conn)
    end

    {:ok, config}
  end
end
