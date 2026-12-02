defmodule RouterosApi.StreamConnectionTest do
  use ExUnit.Case, async: true

  alias RouterosApi.{Error, FakeRouter, StreamConnection}

  # Streams `!re` sentences for the tagged command every 20ms until a
  # `/cancel` arrives, then replies in the order RouterOS 7 does: the
  # "interrupted" trap, the /cancel's own `!done`, then the stream's `!done`.
  defp streaming_router(test) do
    FakeRouter.start(fn socket, _n ->
      FakeRouter.accept_login(socket)
      stream_loop(socket, test)
    end)
  end

  defp stream_loop(socket, test) do
    case FakeRouter.read(socket) do
      {:ok, {_, words}} ->
        send(test, {:command, words})
        emit(socket, find_tag(words), test)

      {:error, _closed} ->
        :ok
    end
  end

  defp find_tag(words) do
    Enum.find_value(words, fn
      ".tag=" <> t -> t
      _ -> nil
    end)
  end

  defp emit(socket, tag, test) do
    case RouterosApi.Protocol.read_sentence(socket, 20) do
      {:error, :timeout} ->
        FakeRouter.reply(socket, [["!re", ".tag=#{tag}", "=rx=1"]])
        emit(socket, tag, test)

      {:ok, {_, ["/cancel", "=tag=" <> ^tag, ".tag=" <> cancel_tag]}} ->
        FakeRouter.reply(socket, [
          ["!trap", ".tag=#{tag}", "=category=2", "=message=interrupted"],
          ["!done", ".tag=#{cancel_tag}"],
          ["!done", ".tag=#{tag}"]
        ])

        stream_loop(socket, test)

      {:error, _} ->
        :ok
    end
  end

  test "cancel is synchronous and the cancel reply does not end the next stream" do
    port = streaming_router(self())
    {:ok, conn} = StreamConnection.start_link(FakeRouter.config(port))

    {:ok, ref1} = StreamConnection.start_stream(conn, ["/interface/monitor-traffic"])
    assert_receive {:stream_data, ^ref1, %{"rx" => "1"}}
    assert :ok = StreamConnection.cancel_stream(conn, ref1)
    refute_receive {:stream_error, ^ref1, _}, 100
    refute_received {:stream_done, ^ref1}

    {:ok, ref2} = StreamConnection.start_stream(conn, ["/interface/monitor-traffic"])
    assert_receive {:stream_data, ^ref2, _}
    assert_receive {:stream_data, ^ref2, _}
    refute_received {:stream_done, ^ref2}
  end

  test "Stream.take/2 cancels the stream and leaves the connection reusable" do
    port = streaming_router(self())
    {:ok, conn} = RouterosApi.Stream.connect(FakeRouter.config(port))

    for _ <- 1..3 do
      {:ok, stream} = RouterosApi.Stream.monitor(conn, ["/interface/monitor-traffic"])
      assert [_, _] = stream |> Stream.take(2) |> Enum.to_list()
    end

    refute_receive {:stream_data, _, _}, 100
  end

  test "the stream is cancelled when its owner exits" do
    test = self()
    port = streaming_router(test)
    {:ok, conn} = StreamConnection.start_link(FakeRouter.config(port))

    owner =
      spawn(fn ->
        {:ok, _ref} = StreamConnection.start_stream(conn, ["/interface/monitor-traffic"])
        send(test, :started)
        Process.sleep(:infinity)
      end)

    assert_receive :started
    Process.exit(owner, :kill)

    assert_receive {:command, ["/interface/monitor-traffic" | _]}
    # Once the cancel completes the connection accepts a new stream.
    assert eventually(fn ->
             match?({:ok, _}, StreamConnection.start_stream(conn, ["/interface/monitor-traffic"]))
           end)
  end

  test "stream data honors the :coerce option" do
    port =
      FakeRouter.start(fn socket, _ ->
        FakeRouter.accept_login(socket)

        for _ <- 1..2 do
          {:ok, {_, words}} = FakeRouter.read(socket)
          tag = find_tag(words)

          FakeRouter.reply(socket, [
            ["!re", ".tag=#{tag}", "=running=yes"],
            ["!done", ".tag=#{tag}"]
          ])
        end

        Process.sleep(:infinity)
      end)

    {:ok, conn} = StreamConnection.start_link(FakeRouter.config(port))

    {:ok, ref} = StreamConnection.start_stream(conn, ["/x"])
    assert_receive {:stream_data, ^ref, %{"running" => true}}
    assert_receive {:stream_done, ^ref}

    {:ok, ref} = StreamConnection.start_stream(conn, ["/x"], coerce: false)
    assert_receive {:stream_data, ^ref, %{"running" => "yes"}}
    assert_receive {:stream_done, ^ref}
  end

  test "Stream raises a :timeout error when no data arrives in time" do
    port =
      FakeRouter.start(fn socket, _ ->
        FakeRouter.accept_login(socket)
        {:ok, {_, words}} = FakeRouter.read(socket)

        tag =
          Enum.find_value(words, fn
            ".tag=" <> t -> t
            _ -> nil
          end)

        {:ok, {_, ["/cancel" | _]}} = FakeRouter.read(socket)
        FakeRouter.reply(socket, [["!done", ".tag=#{tag}"]])
        Process.sleep(:infinity)
      end)

    {:ok, conn} = RouterosApi.Stream.connect(FakeRouter.config(port))
    {:ok, stream} = RouterosApi.Stream.monitor(conn, ["/x"], timeout: 100)

    assert_raise Error, ~r/No stream data within 100ms/, fn -> Enum.to_list(stream) end
  end

  test "the owner gets :stream_error when the router drops the connection" do
    port =
      FakeRouter.start(fn socket, _ ->
        FakeRouter.accept_login(socket)
        {:ok, _} = FakeRouter.read(socket)
        :gen_tcp.close(socket)
      end)

    {:ok, conn} = StreamConnection.start_link(FakeRouter.config(port))
    ref = Process.monitor(conn)
    {:ok, stream_ref} = StreamConnection.start_stream(conn, ["/x"])

    assert_receive {:stream_error, ^stream_ref, %Error{type: :closed}}
    assert_receive {:DOWN, ^ref, :process, ^conn, :normal}
  end

  test "start_link returns an error for an unreachable router" do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)

    assert {:error, %Error{type: :connection_failed}} =
             StreamConnection.start_link(FakeRouter.config(port))
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end
end
