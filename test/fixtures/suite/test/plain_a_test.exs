defmodule Suite.PlainATest do
  use ExUnit.Case, async: true

  test "passes after a while" do
    Suite.ran(__MODULE__)
    Process.sleep(300)
  end
end
