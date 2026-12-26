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
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: ip])
    {:ok, port} = :inet.port(listener)

    ExUnit.Callbacks.start_supervised!(
      {Task, fn -> Enum.each(connections, &accept(listener, &1)) end}
    )

    port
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
