defmodule One.OneTest do
  use ExUnit.Case, async: true

  test "leaves proof that it ran" do
    ran(__MODULE__)
  end

  @tag :slow
  test "is excluded by the test helper" do
    ran(:one_slow)
  end

  defp ran(name),
    do: File.write!(System.fetch_env!("SUITE_LOG"), "#{inspect(name)}\n", [:append])
end
