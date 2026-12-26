defmodule Deadheat.Static do
  @moduledoc """
  The static split: which files a lane runs when there is no store.

  Files are ordered by the SHA-256 of their path and dealt out to the lanes in
  turn. Every lane works this out alone and arrives at the same answer.
  """

  @doc """
  Returns the files of `lane` (from 1) out of `lanes`.

  Paths are relative to the project root, with forward slashes.
  """
  @spec files([Path.t()], pos_integer(), pos_integer()) :: [Path.t()]
  def files(paths, lane, lanes) when lane in 1..lanes//1 do
    paths
    |> Enum.sort_by(&Base.encode16(:crypto.hash(:sha256, &1), case: :lower))
    |> Enum.drop(lane - 1)
    |> Enum.take_every(lanes)
  end
end
