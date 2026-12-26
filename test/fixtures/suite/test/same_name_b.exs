defmodule Suite.SameNameTest do
  use ExUnit.Case, async: true

  test "fails when told to" do
    Process.sleep(500)
    refute Suite.fail?()
  end
end
