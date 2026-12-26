defmodule Suite.FailingTest do
  use ExUnit.Case, async: true

  test "passes" do
    Suite.ran(__MODULE__)
  end

  test "fails when told to" do
    refute Suite.fail?()
  end
end
