defmodule Deadheat.Test.FakeStore do
  @moduledoc "A server that misbehaves in ways a real Redis cannot be made to on demand."

  @doc """
  Serves one connection per list of replies, then stops listening.

  Each reply answers one request. A connection is closed after its last reply;
  `:close` closes it with the request unanswered. A function is given the request
  and returns the reply. Returns the port, which is open on `ip` only.
  """
  def start(connections, ip \\ {127, 0, 0, 1}) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: ip])
    {:ok, port} = :inet.port(listener)

    ExUnit.Callbacks.start_supervised!(
      {Task, fn -> Enum.each(connections, &serve(listener, &1)) end}
    )

    port
  end

  defp serve(listener, replies) do
    {:ok, socket} = :gen_tcp.accept(listener)

    for reply <- replies do
      {:ok, request} = :gen_tcp.recv(socket, 0)
      reply = if is_function(reply), do: reply.(request), else: reply
      if reply != :close, do: :ok = :gen_tcp.send(socket, reply)
    end

    :gen_tcp.close(socket)
  end
end
