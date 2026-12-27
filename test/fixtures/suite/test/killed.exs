defmodule Suite.KilledTest do
  use ExUnit.Case, async: true

  # ExUnit then never reports the module as finished.
  test "kills the process that runs its module" do
    {:parent, runner} = Process.info(self(), :parent)
    Process.exit(runner, :kill)
  end
end
