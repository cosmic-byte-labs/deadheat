# Not matched by *_test.exs: only the test of --warnings-as-errors names it.
defmodule Suite.WarningTest do
  use ExUnit.Case, async: true

  test "passes with a compile warning" do
    unused = 1
    Suite.ran(__MODULE__)
  end
end
