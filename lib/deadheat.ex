defmodule Deadheat do
  @moduledoc """
  Spreads an ExUnit suite over parallel CI lanes that finish together.

  A start step cuts the test files into batches and writes that plan to Redis.
  Every lane then runs `mix deadheat.test`, which claims batches and loads
  their files into a running suite until none is left.

    * `Mix.Tasks.Deadheat.Test` - the command a CI lane runs
    * `Deadheat.Config` - its settings, read from the environment
    * `Deadheat.Lane` - runs one lane on ExUnit
    * `Deadheat.Store` - the Redis operations a lane needs
    * `Deadheat.Static` - the split used when there is no store
    * `Deadheat.Files` - finds the test files
  """
end
