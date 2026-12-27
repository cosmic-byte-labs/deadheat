ExUnit.after_suite(fn %{total: total} -> IO.puts("from a test file: #{total} tests") end)

defmodule Suite.RegistersCallbackTest do
  use ExUnit.Case, async: false

  test "passes" do
    File.write!(System.fetch_env!("SUITE_LOG"), "#{inspect(__MODULE__)}\n", [:append])
  end
end
