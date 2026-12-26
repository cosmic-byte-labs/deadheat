defmodule TwoPaths.UnitTest do
  use ExUnit.Case, async: true

  test "leaves proof that it ran" do
    File.write!(System.fetch_env!("SUITE_LOG"), "#{inspect(__MODULE__)}\n", [:append])
  end
end
