defmodule Deadheat.Lane.LevelTest do
  use ExUnit.Case, async: true

  alias Deadheat.Lane.Level

  # 9000 s of batches of 10 s each, for lanes that run 4 files at a time.
  @batches List.duplicate(10_000, 900)
  @shares [231_000, 65_000, 65_000, 65_000]

  test "a lane with a heavier share leaves what fills the others up to it" do
    # 3 x 166 s x 4 = 1992 s, so it stops when 199 batches are left.
    assert Level.limit(@batches, @shares, 231_000, 4) == 900 - 199
    assert Level.limit(@batches, @shares, 231_000, 8) == 900 - 398
    assert Level.limit(@batches, @shares, 65_000, 4) == 900
  end

  test "exactly as much as the others need is left to them" do
    assert Level.limit([5, 4, 3, 2], [3, 0], 3, 3) == 1
    assert Level.limit([5, 4, 3, 2], [3, 0], 3, 2) == 2
  end

  test "even shares, a single lane and an empty plan leave nothing to others" do
    assert Level.limit([3, 2, 1], [0, 0], 0, 4) == 3
    assert Level.limit([3, 2, 1], [9], 9, 4) == 3
    assert Level.limit([], [9, 0], 9, 4) == 0
  end

  test "a batch without a duration at the end is not left either" do
    assert Level.limit([3, 0], [0, 0], 0, 4) == 2
    assert Level.limit([0, 0], [9, 5], 5, 4) == 2
  end

  test "a lane claims nothing when the others need all of the plan to catch up" do
    assert Level.limit([5, 4, 3], [100, 0], 100, 1) == 0
  end

  test "lanes that differ in their shares are predicted to end together" do
    for shares <- [@shares, [231_000, 120_000, 40_000, 0], [90_000, 90_000, 0]],
        max_cases <- [1, 4, 16] do
      ends = simulate(shares, max_cases)
      # One batch on each lane is as close as it gets.
      assert Enum.max(ends) - Enum.min(ends) <= 2 * div(10_000, max_cases)
    end
  end

  # When each lane ends if it runs a batch in a `max_cases`th of its duration.
  defp simulate(shares, max_cases) do
    limits = for share <- shares, do: Level.limit(@batches, shares, share, max_cases)

    @batches
    |> Enum.with_index()
    |> Enum.reduce(Enum.map(shares, fn _ -> 0 end), fn {ms, index}, times ->
      {time, lane} =
        times
        |> Enum.with_index()
        |> Enum.filter(fn {_, lane} -> index < Enum.at(limits, lane) end)
        |> Enum.min()

      List.replace_at(times, lane, time + div(ms, max_cases))
    end)
    |> Enum.zip_with(shares, &+/2)
  end
end
