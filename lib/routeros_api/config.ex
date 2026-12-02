defmodule RouterosApi.Config do
  @moduledoc """
  Validated connection configuration.

  Built from the map or keyword list passed to `RouterosApi.connect/1`,
  `RouterosApi.Pool.start_link/1`, or `RouterosApi.Stream.connect/1`.

  ## Fields

  - `:host` - Router hostname or IP address (required)
  - `:username` - RouterOS username (required)
  - `:password` - RouterOS password (required)
  - `:port` - Port number (default: 8728 for plain, 8729 for TLS)
  - `:ssl` - Use TLS (default: auto-detected from the port)
  - `:ssl_opts` - Options passed to `:ssl.connect/4`
  - `:timeout` - Timeout in milliseconds for establishing the connection,
    including the TLS handshake and login (default: 5000)
  - `:command_timeout` - Maximum time in milliseconds to wait for a command
    to complete, or `:infinity` (default: 30000). Can be overridden per call.
  - `:coerce` - Convert known boolean properties such as `disabled` and
    `running` to booleans (default: `true`). With `false`, every value is
    returned as the string RouterOS sent. Can be overridden per call. See
    `RouterosApi.Response`.

  The password is excluded from `inspect/2` output so it does not end up in
  logs or crash reports.
  """

  @default_timeout 5_000
  @default_command_timeout 30_000
  @default_plain_port 8728
  @default_tls_port 8729

  @derive {Inspect, except: [:password]}
  @enforce_keys [:host, :port, :username, :password, :ssl]
  defstruct [
    :host,
    :port,
    :username,
    :password,
    :ssl,
    ssl_opts: [],
    timeout: @default_timeout,
    command_timeout: @default_command_timeout,
    coerce: true
  ]

  @type t :: %__MODULE__{
          host: String.t(),
          port: :inet.port_number(),
          username: String.t(),
          password: String.t(),
          ssl: boolean(),
          ssl_opts: [:ssl.tls_client_option()],
          timeout: timeout(),
          command_timeout: timeout(),
          coerce: boolean()
        }

  @doc """
  Builds a config from a map or keyword list.

  Raises `KeyError` if `:host`, `:username`, or `:password` is missing.
  """
  @spec new(t() | map() | keyword()) :: t()
  def new(%__MODULE__{} = config), do: config
  def new(config) when is_list(config), do: config |> Map.new() |> new()

  def new(config) when is_map(config) do
    {port, ssl} = port_and_ssl(Map.get(config, :port), Map.get(config, :ssl))

    %__MODULE__{
      host: Map.fetch!(config, :host),
      username: Map.fetch!(config, :username),
      password: Map.fetch!(config, :password),
      port: port,
      ssl: ssl,
      ssl_opts: Map.get(config, :ssl_opts, []),
      timeout: Map.get(config, :timeout, @default_timeout),
      command_timeout: Map.get(config, :command_timeout, @default_command_timeout),
      coerce: Map.get(config, :coerce, true)
    }
  end

  # An explicit :ssl wins; otherwise TLS is inferred from the port.
  defp port_and_ssl(nil, true), do: {@default_tls_port, true}
  defp port_and_ssl(nil, _ssl), do: {@default_plain_port, false}
  defp port_and_ssl(port, ssl) when is_boolean(ssl), do: {port, ssl}
  defp port_and_ssl(port, nil), do: {port, port == @default_tls_port}
end
