defmodule RouterosApi.ConnectionTest do
  use ExUnit.Case, async: true

  alias RouterosApi.{Auth, Error, FakeRouter}

  describe "connect" do
    test "returns an error without crashing the caller when the router is unreachable" do
      {:ok, listen} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(listen)
      :gen_tcp.close(listen)

      assert {:error, %Error{type: :connection_failed, details: %{reason: :econnrefused}}} =
               RouterosApi.connect(FakeRouter.config(port))

      refute_received {:EXIT, _, _}
    end

    test "returns :auth_failed with the router's message for bad credentials" do
      port = FakeRouter.start(fn socket, _ -> FakeRouter.accept_login(socket) end)

      assert {:error, %Error{type: :auth_failed, message: "invalid user name or password (6)"}} =
               RouterosApi.connect(FakeRouter.config(port, %{password: "wrong"}))
    end

    test "performs the legacy challenge-response login (RouterOS < 6.43)" do
      challenge = "0123456789abcdef0123456789abcdef"
      expected = "00" <> Auth.calculate_hash(FakeRouter.password(), challenge)
      test = self()

      port =
        FakeRouter.start(fn socket, n ->
          # Old routers ignore =password= and answer with a challenge.
          {:ok, {_, ["/login" | _]}} = FakeRouter.read(socket)
          FakeRouter.reply(socket, [["!done", "=ret=#{challenge}"]])

          {:ok, {_, ["/login", "=name=api", "=response=" <> response]}} = FakeRouter.read(socket)
          send(test, {:response, response})
          FakeRouter.reply(socket, [["!done"]])
          FakeRouter.serve_commands(socket, n)
        end)

      assert {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))
      assert_receive {:response, ^expected}
      assert {:ok, [%{"name" => "conn1"}]} = RouterosApi.command(conn, ["/system/identity/print"])
    end

    test "times out a login that never completes" do
      port =
        FakeRouter.start(fn socket, _ ->
          {:ok, _} = FakeRouter.read(socket)
          Process.sleep(:infinity)
        end)

      assert {:error, %Error{type: :connection_failed, details: %{reason: :timeout}}} =
               RouterosApi.connect(FakeRouter.config(port, %{timeout: 200}))
    end
  end

  describe "commands" do
    test "coerce: false returns raw strings, per connection and per call" do
      port =
        FakeRouter.start(fn socket, _n ->
          FakeRouter.accept_login(socket)

          for _ <- 1..3 do
            {:ok, _} = FakeRouter.read(socket)
            FakeRouter.reply(socket, [["!re", "=disabled=true", "=comment=no"], ["!done"]])
          end
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port, %{coerce: false}))

      assert {:ok, [%{"disabled" => "true", "comment" => "no"}]} =
               RouterosApi.command(conn, ["/x"])

      assert {:ok, [%{"disabled" => true, "comment" => "no"}]} =
               RouterosApi.command(conn, ["/x"], coerce: true)

      assert {:ok, [%{"disabled" => "true"}]} = RouterosApi.command(conn, ["/x"])
    end

    test "consume the whole reply after a trap so the next command is not desynced" do
      port =
        FakeRouter.start(fn socket, n ->
          FakeRouter.accept_login(socket)
          {:ok, {_, ["/bad"]}} = FakeRouter.read(socket)

          FakeRouter.reply(socket, [
            ["!trap", "=category=0", "=message=no such command or directory (bad)"],
            ["!trap", "=message=no such command prefix"],
            ["!done"]
          ])

          FakeRouter.serve_commands(socket, n)
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))

      assert {:error, %Error{type: :trap, details: %{category: "0"}}} =
               RouterosApi.command(conn, ["/bad"])

      assert {:ok, [%{"name" => "conn1"}]} = RouterosApi.command(conn, ["/good"])
      assert {:ok, [%{"name" => "conn1"}]} = RouterosApi.command(conn, ["/good"])
    end

    test "time out, then reconnect on the next command" do
      port =
        FakeRouter.start(fn socket, n ->
          FakeRouter.accept_login(socket)
          if n == 1, do: Process.sleep(:infinity), else: FakeRouter.serve_commands(socket, n)
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))

      assert {:error, %Error{type: :timeout}} =
               RouterosApi.command(conn, ["/slow"], timeout: 100)

      assert {:ok, [%{"name" => "conn2"}]} = RouterosApi.command(conn, ["/x"])
    end

    test "honor the configured command_timeout" do
      port =
        FakeRouter.start(fn socket, _ ->
          FakeRouter.accept_login(socket)
          Process.sleep(:infinity)
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port, %{command_timeout: 100}))
      assert {:error, %Error{type: :timeout}} = RouterosApi.command(conn, ["/slow"])
    end

    test "report a dropped connection, then reconnect on the next command" do
      port =
        FakeRouter.start(fn socket, n ->
          FakeRouter.accept_login(socket)

          if n == 1 do
            {:ok, _} = FakeRouter.read(socket)
            :gen_tcp.close(socket)
          else
            FakeRouter.serve_commands(socket, n)
          end
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))
      assert {:error, %Error{type: :closed}} = RouterosApi.command(conn, ["/x"])
      assert Process.alive?(conn)
      assert {:ok, [%{"name" => "conn2"}]} = RouterosApi.command(conn, ["/x"])
    end

    test "reconnect before sending if the router closed the idle connection" do
      port =
        FakeRouter.start(fn socket, n ->
          FakeRouter.accept_login(socket)
          if n == 1, do: :gen_tcp.close(socket), else: FakeRouter.serve_commands(socket, n)
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))
      assert_receive {:fake_router, :connected, 1}
      Process.sleep(50)

      # The command is not sent on the dead socket and does not fail.
      assert {:ok, [%{"name" => "conn2"}]} = RouterosApi.command(conn, ["/x"])
    end

    test "report a !fatal with its reason and reconnect afterwards" do
      port =
        FakeRouter.start(fn socket, n ->
          FakeRouter.accept_login(socket)

          if n == 1 do
            {:ok, _} = FakeRouter.read(socket)
            FakeRouter.reply(socket, [["!fatal", "session terminated on request"]])
            :gen_tcp.close(socket)
          else
            FakeRouter.serve_commands(socket, n)
          end
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))

      assert {:error, %Error{type: :fatal, message: "session terminated on request"}} =
               RouterosApi.command(conn, ["/x"])

      assert {:ok, [%{"name" => "conn2"}]} = RouterosApi.command(conn, ["/x"])
    end

    test "return an error tuple for a stopped connection" do
      port =
        FakeRouter.start(fn socket, n ->
          FakeRouter.accept_login(socket) && FakeRouter.serve_commands(socket, n)
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))
      :ok = RouterosApi.disconnect(conn)

      assert {:error, %Error{type: :closed}} = RouterosApi.command(conn, ["/x"])
      assert :ok = RouterosApi.disconnect(conn)
    end

    test "command!/2 raises RouterosApi.Error" do
      port =
        FakeRouter.start(fn socket, _ ->
          FakeRouter.accept_login(socket)
          {:ok, _} = FakeRouter.read(socket)
          FakeRouter.reply(socket, [["!trap", "=message=no such item"], ["!done"]])
          Process.sleep(:infinity)
        end)

      {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))

      assert_raise Error, "RouterOS API Error (trap): no such item", fn ->
        RouterosApi.command!(conn, ["/x"])
      end
    end
  end

  test "the password does not appear in inspected state" do
    port =
      FakeRouter.start(fn socket, n ->
        FakeRouter.accept_login(socket) && FakeRouter.serve_commands(socket, n)
      end)

    {:ok, conn} = RouterosApi.connect(FakeRouter.config(port))

    refute inspect(:sys.get_state(conn)) =~ FakeRouter.password()
  end
end
