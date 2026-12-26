defmodule Suite.TwoModulesTest.One do
  use ExUnit.Case, async: true

  test "passes" do
    Suite.ran(__MODULE__)
    Process.sleep(100)
  end
end

defmodule Suite.TwoModulesTest.Two do
  use ExUnit.Case, async: true

  test "passes" do
    Suite.ran(__MODULE__)
    Process.sleep(100)
  end
end
