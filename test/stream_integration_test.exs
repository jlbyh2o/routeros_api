defmodule RouterosApi.StreamIntegrationTest do
  @moduledoc """
  Integration tests for streaming with real router.
  Requires RouterOS 7.x with API access.

  These tests are tagged with :integration and :streaming and are excluded by default.
  Run with: mix test --include integration
  """

  use ExUnit.Case

  @moduletag :integration
  @moduletag :streaming

  # Test configuration - update these for your environment
  @test_host System.get_env("ROUTER_HOST", "10.242.1.114")
  @test_user System.get_env("ROUTER_USER", "admin")
  @test_pass System.get_env("ROUTER_PASS", "password")

  defp config do
    %{
      host: @test_host,
      username: @test_user,
      password: @test_pass
    }
  end

  describe "Stream.connect/1" do
    test "connects to router" do
      assert {:ok, conn} = RouterosApi.Stream.connect(config())
      assert is_pid(conn)
      assert Process.alive?(conn)

      RouterosApi.Stream.disconnect(conn)
    end

    test "returns error for invalid host" do
      invalid_config = %{config() | host: "invalid.host.local"}
      assert {:error, _reason} = RouterosApi.Stream.connect(invalid_config)
    end
  end

  describe "Stream.monitor/3" do
    setup do
      {:ok, conn} = RouterosApi.Stream.connect(config())
      on_exit(fn -> RouterosApi.Stream.disconnect(conn) end)
      {:ok, conn: conn}
    end

    test "streams interface traffic data", %{conn: conn} do
      # Get first interface to monitor
      {:ok, sync_conn} = RouterosApi.connect(config())
      {:ok, interfaces} = RouterosApi.command(sync_conn, ["/interface/print"])
      RouterosApi.disconnect(sync_conn)

      # Skip if no interfaces
      if Enum.empty?(interfaces) do
        IO.puts("Skipping: No interfaces found")
      else
        interface = hd(interfaces)["name"]

        {:ok, stream} =
          RouterosApi.Stream.monitor(conn, [
            "/interface/monitor-traffic",
            "=interface=#{interface}",
            "=duration=3s"
          ])

        # Collect samples
        samples = stream |> Enum.to_list()

        # Should have received some samples
        assert samples != []

        # Each sample should have traffic data
        sample = hd(samples)
        assert Map.has_key?(sample, "rx-bits-per-second") or Map.has_key?(sample, "name")
      end
    end

    test "can take limited samples", %{conn: conn} do
      {:ok, sync_conn} = RouterosApi.connect(config())
      {:ok, interfaces} = RouterosApi.command(sync_conn, ["/interface/print"])
      RouterosApi.disconnect(sync_conn)

      if Enum.empty?(interfaces) do
        IO.puts("Skipping: No interfaces found")
      else
        interface = hd(interfaces)["name"]

        {:ok, stream} =
          RouterosApi.Stream.monitor(conn, [
            "/interface/monitor-traffic",
            "=interface=#{interface}"
          ])

        # Take only 3 samples
        samples = stream |> Stream.take(3) |> Enum.to_list()

        assert length(samples) == 3
      end
    end

    test "handles invalid command", %{conn: conn} do
      {:ok, stream} =
        RouterosApi.Stream.monitor(conn, [
          "/interface/monitor-traffic",
          "=interface=nonexistent_interface_12345"
        ])

      # Should raise an error when consuming
      assert_raise RouterosApi.Error, fn ->
        stream |> Enum.to_list()
      end
    end
  end

  describe "Stream.cancel/2" do
    setup do
      {:ok, conn} = RouterosApi.Stream.connect(config())
      on_exit(fn -> RouterosApi.Stream.disconnect(conn) end)
      {:ok, conn: conn}
    end

    test "can cancel active stream", %{conn: conn} do
      {:ok, sync_conn} = RouterosApi.connect(config())
      {:ok, interfaces} = RouterosApi.command(sync_conn, ["/interface/print"])
      RouterosApi.disconnect(sync_conn)

      if Enum.empty?(interfaces) do
        IO.puts("Skipping: No interfaces found")
      else
        interface = hd(interfaces)["name"]

        # Start stream (it needs a ref to cancel, which we get from start_stream directly)
        {:ok, ref} =
          RouterosApi.StreamConnection.start_stream(conn, [
            "/interface/monitor-traffic",
            "=interface=#{interface}"
          ])

        # Wait for some data
        receive do
          {:stream_data, ^ref, _data} -> :ok
        after
          5000 -> flunk("No data received")
        end

        # Cancel is synchronous: once it returns the router has confirmed it.
        assert :ok = RouterosApi.Stream.cancel(conn, ref)

        # A cancelled stream sends neither :stream_done nor :stream_error.
        refute_receive {:stream_done, ^ref}, 500
        refute_receive {:stream_error, ^ref, _}

        # The connection is immediately usable for a new stream, and the
        # cancel's own reply must not end it early.
        {:ok, stream} =
          RouterosApi.Stream.monitor(conn, [
            "/interface/monitor-traffic",
            "=interface=#{interface}"
          ])

        assert [_, _] = stream |> Stream.take(2) |> Enum.to_list()
      end
    end
  end

  describe "sequential streams" do
    setup do
      {:ok, conn} = RouterosApi.Stream.connect(config())
      on_exit(fn -> RouterosApi.Stream.disconnect(conn) end)
      {:ok, conn: conn}
    end

    test "can run multiple streams sequentially", %{conn: conn} do
      {:ok, sync_conn} = RouterosApi.connect(config())
      {:ok, interfaces} = RouterosApi.command(sync_conn, ["/interface/print"])
      RouterosApi.disconnect(sync_conn)

      if Enum.empty?(interfaces) do
        IO.puts("Skipping: No interfaces found")
      else
        interface = hd(interfaces)["name"]

        # First stream
        {:ok, stream1} =
          RouterosApi.Stream.monitor(conn, [
            "/interface/monitor-traffic",
            "=interface=#{interface}",
            "=duration=2s"
          ])

        samples1 = stream1 |> Stream.take(2) |> Enum.to_list()
        assert length(samples1) == 2

        # Small delay to ensure cleanup
        Process.sleep(100)

        # Second stream on same connection
        {:ok, stream2} =
          RouterosApi.Stream.monitor(conn, [
            "/interface/monitor-traffic",
            "=interface=#{interface}",
            "=duration=2s"
          ])

        samples2 = stream2 |> Stream.take(2) |> Enum.to_list()
        assert length(samples2) == 2
      end
    end
  end
end
