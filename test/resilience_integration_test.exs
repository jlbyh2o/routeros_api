defmodule RouterosApi.ResilienceIntegrationTest do
  @moduledoc """
  Error-handling behavior against a real router.

  Uses ROUTER_HOST / ROUTER_USER / ROUTER_PASS / ROUTER_PORT, plus
  ROUTER_SSL_PORT for TLS and ROUTER_LEGACY_HOST (a router older than
  6.43, same credentials) for the `:legacy_integration` tests.
  """

  use ExUnit.Case

  alias RouterosApi.Error

  @moduletag :integration

  defp config(extra \\ %{}) do
    Map.merge(
      %{
        host: System.get_env("ROUTER_HOST", "10.242.1.114"),
        port: String.to_integer(System.get_env("ROUTER_PORT", "8728")),
        username: System.get_env("ROUTER_USER", "admin"),
        password: System.get_env("ROUTER_PASS", "password")
      },
      extra
    )
  end

  test "commands after a trap get their own replies" do
    {:ok, conn} = RouterosApi.connect(config())

    # RouterOS 7 answers this with two !trap sentences followed by !done.
    assert {:error, %Error{type: :trap}} = RouterosApi.command(conn, ["/invalid/command"])

    for _ <- 1..3 do
      assert {:ok, [%{"name" => _}]} = RouterosApi.command(conn, ["/system/identity/print"])
    end
  end

  test "an empty result is an empty list" do
    {:ok, conn} = RouterosApi.connect(config())

    assert {:ok, []} =
             RouterosApi.command(conn, ["/interface/print", "?name=no-such-interface-xyz"])
  end

  test "a command that never finishes times out and the connection recovers" do
    {:ok, conn} = RouterosApi.connect(config())
    {:ok, [iface | _]} = RouterosApi.command(conn, ["/interface/print"])

    # monitor-traffic without =once= streams forever.
    assert {:error, %Error{type: :timeout}} =
             RouterosApi.command(
               conn,
               ["/interface/monitor-traffic", "=interface=#{iface["name"]}"],
               timeout: 1_500
             )

    assert {:ok, [%{"name" => _}]} = RouterosApi.command(conn, ["/system/identity/print"])
  end

  test "wrong password is reported as :auth_failed" do
    assert {:error, %Error{type: :auth_failed}} =
             RouterosApi.connect(config(%{password: "definitely-wrong"}))
  end

  test "a pool keeps working after errors and timeouts" do
    name = :resilience_pool
    start_supervised!({RouterosApi.Pool, [name: name, pool_size: 2] ++ Map.to_list(config())})
    {:ok, [iface | _]} = RouterosApi.command(name, ["/interface/print"])

    assert {:error, %Error{type: :trap}} = RouterosApi.command(name, ["/invalid/command"])

    assert {:error, %Error{type: :timeout}} =
             RouterosApi.command(
               name,
               ["/interface/monitor-traffic", "=interface=#{iface["name"]}"],
               timeout: 1_000
             )

    results =
      1..10
      |> Task.async_stream(fn _ -> RouterosApi.command(name, ["/system/identity/print"]) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, [%{"name" => _}]}, &1))
  end

  @tag :ssl_integration
  test "TLS connections survive idle periods and errors" do
    port = String.to_integer(System.get_env("ROUTER_SSL_PORT", "8729"))
    {:ok, conn} = RouterosApi.connect(config(%{port: port, ssl_opts: [verify: :verify_none]}))

    assert {:error, %Error{type: :trap}} = RouterosApi.command(conn, ["/invalid/command"])
    Process.sleep(200)
    assert {:ok, [%{"name" => _}]} = RouterosApi.command(conn, ["/system/identity/print"])
  end

  describe "RouterOS before 6.43" do
    @describetag :legacy_integration

    defp legacy_config(extra \\ %{}) do
      config(Map.put(extra, :host, System.get_env("ROUTER_LEGACY_HOST", "10.242.1.115")))
    end

    test "logs in with the challenge-response method" do
      {:ok, conn} = RouterosApi.connect(legacy_config())

      assert {:ok, [%{"version" => "6." <> _}]} =
               RouterosApi.command(conn, ["/system/resource/print"])
    end

    test "rejects a wrong password" do
      assert {:error, %Error{type: :auth_failed}} =
               RouterosApi.connect(legacy_config(%{password: "definitely-wrong"}))
    end
  end
end
