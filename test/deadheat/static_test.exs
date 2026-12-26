defmodule Deadheat.StaticTest do
  use ExUnit.Case, async: true

  alias Deadheat.Static

  @paths for n <- 1..20, do: "test/f#{n}_test.exs"

  test "agrees with the sha256sum tool" do
    # a 0d6fe2ae, c 6af2bbbb, b b4e4f7e7
    paths = ["test/a_test.exs", "test/b_test.exs", "test/c_test.exs"]
    assert Static.files(paths, 1, 2) == ["test/a_test.exs", "test/b_test.exs"]
    assert Static.files(paths, 2, 2) == ["test/c_test.exs"]
  end

  test "deals the files out in the order of their SHA-256" do
    sorted = Enum.sort_by(@paths, &:crypto.hash(:sha256, &1))

    for lane <- 1..3 do
      expected = for {path, i} <- Enum.with_index(sorted), rem(i, 3) + 1 == lane, do: path
      assert Static.files(@paths, lane, 3) == expected
    end
  end

  test "does not depend on the order of the input" do
    assert Static.files(Enum.reverse(@paths), 2, 3) == Static.files(@paths, 2, 3)
  end

  test "leaves a lane empty when there are fewer files than lanes" do
    lanes = for lane <- 1..3, do: Static.files(["test/a_test.exs"], lane, 3)
    assert lanes == [["test/a_test.exs"], [], []]
  end
end
