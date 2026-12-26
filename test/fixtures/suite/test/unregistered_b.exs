defmodule Suite.UnregisteredBTest do
  use ExUnit.Case, async: true, register: false

  test "never runs" do
    flunk("not reached")
  end
end
