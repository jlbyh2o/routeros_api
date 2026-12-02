defmodule RouterosApi.FakeRouter do
  @moduledoc false
  # A minimal RouterOS API server for tests. Each accepted connection runs
  # `handler.(socket, conn_number)` in its own process. Handlers use the
  # helpers below to script the router's side of the conversation.

  alias RouterosApi.Protocol

  @username "api"
  @password "secret"

  def username, do: @username
  def password, do: @password

  @doc "Starts a listener; returns the port. The listener dies with the caller."
  def start(handler) when is_function(handler, 2) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    owner = self()

    acceptor =
      spawn_link(fn ->
        Process.flag(:trap_exit, false)
        accept_loop(listen, handler, owner, 1)
      end)

    :ok = :gen_tcp.controlling_process(listen, acceptor)
    port
  end

  def config(port, extra \\ %{}) do
    Map.merge(%{host: "127.0.0.1", port: port, username: @username, password: @password}, extra)
  end

  defp accept_loop(listen, handler, owner, n) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn(fn -> run_handler(socket, handler, owner, n) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept_loop(listen, handler, owner, n + 1)

      {:error, _} ->
        :ok
    end
  end

  defp run_handler(socket, handler, owner, n) do
    receive do
      :go -> :ok
    end

    send(owner, {:fake_router, :connected, n})
    handler.(socket, n)
  end

  @doc "Accepts the 6.43+ login with the standard credentials."
  def accept_login(socket) do
    {:ok, {_, ["/login", "=name=" <> user, "=password=" <> pass]}} = read(socket)

    if user == @username and pass == @password do
      reply(socket, [["!done"]])
    else
      reply(socket, [["!trap", "=message=invalid user name or password (6)"], ["!done"]])
      :rejected
    end
  end

  @doc "Reads one sentence (5s timeout)."
  def read(socket), do: Protocol.read_sentence(socket, 5_000)

  @doc "Writes sentences."
  def reply(socket, sentences) do
    Enum.each(sentences, &Protocol.write_sentence(socket, &1))
  end

  @doc "Answers every command with a single `!re =name=<n>` and `!done`, forever."
  def serve_commands(socket, n) do
    case read(socket) do
      {:ok, {_, _words}} ->
        reply(socket, [["!re", "=name=conn#{n}"], ["!done"]])
        serve_commands(socket, n)

      {:error, _} ->
        :ok
    end
  end
end
