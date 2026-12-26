defmodule Suite.ParameterizedTest do
  use ExUnit.Case, async: true, parameterize: [%{n: 1}, %{n: 2}, %{n: 3}]

  test "passes", %{n: n} do
    Suite.ran({__MODULE__, n})
    Process.sleep(n * 50)
  end
end
