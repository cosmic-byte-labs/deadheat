defmodule Suite.FailingSetupAllTest do
  use ExUnit.Case, async: true

  setup_all do
    Suite.ran(__MODULE__)
    if Suite.fail?(), do: raise("setup_all fails when told to")
    :ok
  end

  test "is invalid when setup_all failed" do
    :ok
  end
end
