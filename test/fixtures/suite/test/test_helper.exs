ExUnit.start()

ExUnit.after_suite(fn %{total: total, failures: failures} ->
  IO.puts("after_suite: #{total} tests, #{failures} failed")
end)
