defmodule Suite.GroupedTest do
  use ExUnit.Case, async: true, group: :shared

  test "passes" do
    Suite.ran(__MODULE__)
  end
end
