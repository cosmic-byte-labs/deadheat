defmodule Deadheat.Lane.Formatter do
  @moduledoc """
  An ExUnit formatter that reports module starts and finishes to the tracker.

  ExUnit starts it next to the usual formatters and hands it the ExUnit
  configuration, where the lane has put the tracker as `:deadheat_tracker`.
  Times are taken here, as this process never waits for the store.
  """

  use GenServer

  alias Deadheat.Lane.Tracker

  @impl true
  def init(opts), do: {:ok, Keyword.fetch!(opts, :deadheat_tracker)}

  @impl true
  def handle_cast({:module_started, %ExUnit.TestModule{name: module}}, tracker) do
    Tracker.module_started(tracker, module, System.monotonic_time())
    {:noreply, tracker}
  end

  def handle_cast({:module_finished, %ExUnit.TestModule{name: module} = info}, tracker) do
    failed? = failed?(info) or Enum.any?(info.tests, &failed?/1)
    tests = Enum.map(info.tests, &{&1.name, &1.time})
    Tracker.module_finished(tracker, module, System.monotonic_time(), failed?, tests)
    {:noreply, tracker}
  end

  def handle_cast(_event, tracker), do: {:noreply, tracker}

  defp failed?(%{state: {tag, _}}) when tag in [:failed, :invalid], do: true
  defp failed?(_), do: false
end
