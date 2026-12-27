defmodule Deadheat.Lane.Level do
  @moduledoc """
  Works out how much of the plan a lane leaves to lanes with a lighter share.

  A lane runs its fixed share after the batches it has claimed. Were all lanes
  to claim until none is left, the one with the heaviest share would end last,
  by as much as its share is heavier. So it stops claiming while the rest of the
  plan is just enough to keep the other lanes busy for that long.

  Take shares of 231, 65, 65 and 65 seconds and lanes that run 4 files at a time.
  Three lanes have 166 seconds to fill, which takes 3 x 166 x 4 = 1992 seconds of
  files. The first lane stops claiming when no more than that is left.

  This assumes that the other lanes are as fast as this one and run as many files
  at a time. When they are slower they end later than this lane, which does not
  claim again after its share. A lane with the lightest share has no limit, so all
  batches are claimed as long as one such lane gets to the end of the queue.
  """

  @doc """
  The number of batches to stop at: the lane claims none with this index or a
  higher one.

  `batches` are the predicted durations in claim order and `shares` those of all
  shares, in ms. A lane runs `max_cases` files of a batch at a time but only one
  of its share, so a second of its share weighs as much as `max_cases` seconds of
  batches.
  """
  @spec limit([non_neg_integer()], [non_neg_integer()], non_neg_integer(), pos_integer()) ::
          non_neg_integer()
  def limit(batches, shares, own_share, max_cases) do
    to_leave = max_cases * Enum.sum_by(shares, &max(own_share - &1, 0))

    # Without this, batches of 0 ms at the end would be left although nothing is.
    if to_leave == 0,
      do: length(batches),
      else: batches |> Enum.reverse() |> Enum.scan(&+/2) |> Enum.count(&(&1 > to_leave))
  end
end
