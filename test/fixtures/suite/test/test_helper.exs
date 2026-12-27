ExUnit.start()
if System.get_env("SUITE_MAX_FAILURES") == "1", do: ExUnit.configure(max_failures: 1)

# The last one registered runs first.
ExUnit.after_suite(fn %{total: total, failures: failures} ->
  IO.puts("after_suite: #{total} tests, #{failures} failed")
end)

ExUnit.after_suite(fn _result ->
  case System.get_env("SUITE_CALLBACK") do
    nil -> :ok
    "raise" -> raise "residue found"
    "throw" -> throw(:residue_found)
    "exit" -> exit(:residue_found)
    "exit normally" -> exit(:normal)
    "halt" -> System.halt(0)
  end
end)

ExUnit.after_suite(fn _result -> IO.puts("callback before the failing one") end)
