# Not matched by *_test.exs: only the test of the filters names it.
defmodule Suite.TaggedTest do
  use ExUnit.Case, async: true

  @moduletag :slow

  setup_all do
    Suite.ran(:tagged_setup_all)
  end

  test "is slow" do
    Suite.ran(__MODULE__)
  end

  @tag :ci
  test "is slow and for CI" do
    Suite.ran(:tagged_ci)
  end
end
