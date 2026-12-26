# The compiler warns about the second module, but ExUnit runs both.
defmodule Suite.SameNameTwiceTest do
  use ExUnit.Case, async: true

  test "passes" do
    :ok
  end
end

defmodule Suite.SameNameTwiceTest do
  use ExUnit.Case, async: true

  test "fails when told to" do
    Process.sleep(200)
    refute Suite.fail?()
  end
end
