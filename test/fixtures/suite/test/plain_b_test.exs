defmodule Suite.PlainBTest do
  use ExUnit.Case, async: true

  test "passes" do
    Suite.ran(__MODULE__)
  end

  @tag :skip
  test "a skipped test does not fail the file" do
    flunk("not reached")
  end
end
