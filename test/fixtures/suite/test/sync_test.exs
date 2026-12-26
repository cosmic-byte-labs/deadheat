defmodule Suite.SyncTest do
  use ExUnit.Case, async: false

  # ExUnit runs sync modules after every async one, once loading has ended.
  # The batches of this lane must be marked done by then, not after the suite.
  test "the lane has marked its batches done" do
    Suite.ran(__MODULE__)

    if System.fetch_env!("DEADHEAT_MODE") == "pull" do
      {:ok, conn} = Redix.start_link(System.fetch_env!("DEADHEAT_REDIS_URL"))
      run = "deadheat:{#{System.fetch_env!("DEADHEAT_RUN_KEY")}}"
      holders = Redix.command!(conn, ["HGETALL", run <> ":holders"]) |> Enum.chunk_every(2)
      lane = System.fetch_env!("DEADHEAT_LANE")
      mine = for [index, ^lane] <- holders, not String.starts_with?(index, "claim:"), do: "b" <> index

      assert eventually(fn -> mine -- Redix.command!(conn, ["HKEYS", run <> ":done"]) == [] end)
    end
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end
end
