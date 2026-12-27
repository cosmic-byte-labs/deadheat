defmodule Deadheat.Test.FakeStore do
  @moduledoc "A server that misbehaves in ways a real Redis cannot be made to on demand."

  @doc """
  Serves one connection per list of replies, then stops listening.

  Each reply answers one request. A connection is closed after its last reply;
  `:close` closes it with the request unanswered. A function is given the request
  and returns the reply. `{tls, replies}` speaks TLS, with these server options,
  and ends the connection when the handshake fails. Returns the port, which is
  open on `ip` only.
  """
  def start(connections, ip \\ {127, 0, 0, 1}) do
    {listener, port} = listen(ip)

    ExUnit.Callbacks.start_supervised!(
      {Task, fn -> Enum.each(connections, &accept(listener, &1)) end}
    )

    port
  end

  @doc """
  Connects like `Deadheat.Store.connect/1`, until the test ends.

  Such a connection outlives its test and keeps trying the port, which by then may
  be another test's. There it would use up a list of replies.
  """
  def connect(url) do
    with {:ok, store} <- Deadheat.Store.connect(url) do
      # Redix.stop/1 could wait for a connection attempt, or fail when the server closes.
      ExUnit.Callbacks.on_exit(fn -> Process.exit(store, :kill) end)
      {:ok, store}
    end
  end

  @doc """
  Listens on a free port of `ip` until the test ends. Returns the socket and the port.

  A port of an IPv6 address is refused at 127.0.0.1. Left alone, it may be open
  there in another program, which a client of `localhost` would then reach first.
  """
  def listen(ip) when tuple_size(ip) == 4 do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: ip])
    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  def listen(ip) do
    # Bound but not listening: refuses connections and keeps other programs out.
    {:ok, holder} = :socket.open(:inet, :stream, :tcp)
    ExUnit.Callbacks.on_exit(fn -> :socket.close(holder) end)
    :ok = :socket.bind(holder, %{family: :inet, addr: {127, 0, 0, 1}, port: 0})
    {:ok, %{port: port}} = :socket.sockname(holder)

    case :gen_tcp.listen(port, [:binary, active: false, ip: ip]) do
      {:ok, listener} -> {listener, port}
      {:error, :eaddrinuse} -> listen(ip)
    end
  end

  defp accept(listener, connection) do
    {:ok, socket} = :gen_tcp.accept(listener)

    case connection do
      {tls, replies} ->
        with {:ok, socket} <- :ssl.handshake(socket, [log_level: :none] ++ tls, 5_000),
             do: serve(:ssl, socket, replies)

      replies ->
        serve(:gen_tcp, socket, replies)
    end
  end

  defp serve(transport, socket, replies) do
    for reply <- replies do
      {:ok, request} = transport.recv(socket, 0)
      reply = if is_function(reply), do: reply.(request), else: reply
      if reply != :close, do: :ok = transport.send(socket, reply)
    end

    transport.close(socket)
  end
end
