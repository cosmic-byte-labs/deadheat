defmodule Deadheat.Store.CrashReports do
  @moduledoc """
  Keeps the crash reports of the store connection out of the log.

  A Redix process that stops, because the server refuses the login for example,
  has OTP print its state, which holds the user name and password. The error
  itself reaches the lane as the result of its next command, so nothing is lost.
  """

  @doc """
  Drops the reports of Redix processes that the calling process starts.

  Redix connections of the project under test keep theirs.
  """
  @spec silence() :: :ok
  def silence do
    owner = self()
    id = :"deadheat_store_#{:erlang.pid_to_list(owner)}"
    # Answers an error when it is there already.
    _ = :logger.add_primary_filter(id, {&filter/2, owner})
    :ok
  end

  # Runs in the process that logs.
  defp filter(%{msg: {:report, _}}, owner) do
    case {Process.get(:"$initial_call"), Process.get(:"$ancestors")} do
      {{Redix.Connection, _, _}, [^owner | _]} -> :stop
      {{Redix.SocketOwner, _, _}, [_connection, ^owner | _]} -> :stop
      _ -> :ignore
    end
  end

  defp filter(_event, _owner), do: :ignore
end
