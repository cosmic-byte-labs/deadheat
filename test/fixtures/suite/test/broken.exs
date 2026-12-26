# Not matched by *_test.exs: only the plan of one integration test names it.
defmodule Suite.BrokenTest do
  use ExUnit.Case, async: true

  test "does not compile" do
    undefined_variable
  end
end
