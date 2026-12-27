ExUnit.after_suite(fn %{total: total} ->
  if System.get_env("SUITE_FILE_CALLBACK") == "raise", do: raise("raised in a test file")
  IO.puts("from a test file: #{total} tests")
end)

defmodule Suite.RegistersCallbackTest do
  use ExUnit.Case, async: false

  test "passes" do
    File.write!(System.fetch_env!("SUITE_LOG"), "#{inspect(__MODULE__)}\n", [:append])
  end
end
