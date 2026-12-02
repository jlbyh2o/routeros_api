defmodule RouterosApi.PoolUnitTest do
  use ExUnit.Case, async: true

  alias RouterosApi.{Error, FakeRouter, Pool}

  defp pool_name, do: :"pool_#{System.unique_integer([:positive])}"

  test "starts while the router is down and recovers when it comes back" do
    # Reserve a port with nothing listening on it.
    {:ok, listen} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)

    name = pool_name()
    start_supervised!({Pool, [name: name, pool_size: 2] ++ Map.to_list(FakeRouter.config(port))})

    assert {:error, %Error{type: :connection_failed}} =
             RouterosApi.command(name, ["/system/identity/print"])

    # Router comes up on the same port.
    {:ok, listen} = :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true])

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      FakeRouter.accept_login(socket)
      FakeRouter.serve_commands(socket, 1)
    end)

    assert {:ok, [%{"name" => "conn1"}]} = RouterosApi.command(name, ["/system/identity/print"])
  end

  test "returns a timeout error when no connection is free" do
    port =
      FakeRouter.start(fn socket, _ ->
        FakeRouter.accept_login(socket)
        Process.sleep(:infinity)
      end)

    name = pool_name()
    start_supervised!({Pool, [name: name, pool_size: 1] ++ Map.to_list(FakeRouter.config(port))})

    # Occupies the only connection.
    Task.start(fn -> RouterosApi.command(name, ["/slow"], timeout: 2_000) end)
    Process.sleep(100)

    assert {:error, %Error{type: :timeout, message: "No pool connection available" <> _}} =
             RouterosApi.command(name, ["/x"], pool_timeout: 100)
  end

  test "returns an error for a pool that is not running" do
    assert {:error, %Error{type: :closed}} = RouterosApi.command(:no_such_pool, ["/x"])
  end

  test "fails fast at boot when required config is missing" do
    assert_raise KeyError, fn -> Pool.start_link(name: pool_name(), host: "127.0.0.1") end
  end
end
