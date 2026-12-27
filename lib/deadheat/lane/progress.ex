defmodule Deadheat.Lane.Progress do
  @moduledoc """
  How far the loaded units (batches and the fixed share) of a lane have come.

  A pure structure fed with two things: what each unit's files defined, once
  loaded, and every test module start and finish. ExUnit runs modules while
  files are still loading, so the events of a module may arrive before the unit
  that defined it does.

  Runs are counted by module name. ExUnit runs a module once for each time it
  was registered: once per set of parameters, and again for every other module
  defined under the same name. A module that was never registered, because of
  `use ExUnit.Case, register: false`, never runs.
  """

  alias Deadheat.Lane.Piece
  alias Deadheat.Store

  @type kind :: :async | :sync | :grouped

  @typedoc "A loaded file and the test modules it defined."
  @type loaded_file :: {Path.t(), %{module() => kind()}}

  @typedoc """
  What a file came to. `kind` is `nil` when it defined no test module and `ms`
  when it has no usable duration, as when none of its modules ran. `tests` tells how
  long each test of a sync file took, under its name in the plan. It is empty for
  other files.
  """
  @type outcome :: %{
          path: Path.t(),
          passed?: boolean(),
          kind: kind() | nil,
          ms: non_neg_integer() | nil,
          tests: [{String.t(), non_neg_integer()}]
        }

  @typedoc "The tests of one module run and how long each took, in microseconds."
  @type test_times :: [{name :: atom(), non_neg_integer()}]

  @type t :: %__MODULE__{
          units: %{Store.unit() => [loaded_file()]},
          modules: %{module() => map()}
        }

  defstruct units: %{}, modules: %{}

  @no_runs %{
    registered: 0,
    async: 0,
    started: 0,
    finished: 0,
    time: 0,
    failed?: false,
    tests: []
  }

  # No test file takes a day. More is a mistake in the bookkeeping, and history
  # that wrong would spoil the plans of many runs.
  @longest_ms 24 * 60 * 60 * 1000

  @doc "Adds a unit whose files have been loaded."
  @spec loaded(t(), Store.unit(), [loaded_file()]) :: t()
  def loaded(progress, unit, files), do: put_in(progress.units[unit], files)

  @doc """
  Counts `runs` that ExUnit is going to make of a module.

  `async?` tells whether they may start while files are still being loaded.
  """
  @spec registered(t(), module(), non_neg_integer(), boolean()) :: t()
  def registered(progress, module, runs, async?) do
    update(progress, module, fn counts ->
      async = if async?, do: runs, else: 0
      %{counts | registered: counts.registered + runs, async: counts.async + async}
    end)
  end

  @doc "Counts the start of a module at monotonic time `at` (native unit)."
  @spec started(t(), module(), integer()) :: t()
  def started(progress, module, at) do
    update(progress, module, &%{&1 | started: &1.started + 1, time: &1.time - at})
  end

  @doc "Counts the end of a module at monotonic time `at` (native unit)."
  @spec finished(t(), module(), integer(), boolean(), test_times()) :: t()
  def finished(progress, module, at, failed?, tests \\ []) do
    update(progress, module, fn counts ->
      %{
        counts
        | finished: counts.finished + 1,
          time: counts.time + at,
          failed?: counts.failed? or failed?,
          tests: tests ++ counts.tests
      }
    end)
  end

  @doc """
  Tells whether ExUnit has started every module that it can start by now.

  Only async modules without a group count: ExUnit holds back the others until
  loading has ended, so waiting for them would never end.
  """
  @spec all_started?(t()) :: boolean()
  def all_started?(progress) do
    Enum.all?(progress.units, fn {_unit, files} ->
      all_modules?(progress, files, &(&1.started >= &1.async))
    end)
  end

  @doc "The units of which every module has run as often as it was registered."
  @spec finished_units(t()) :: [Store.unit()]
  def finished_units(progress) do
    units_with(progress, &(&1.registered > 0 and complete?(&1)))
  end

  @doc """
  The units with nothing left to run once the suite has ended.

  Other than `finished_units/1` it counts modules that were never registered.
  Before the end they might still be.
  """
  @spec ended_units(t()) :: [Store.unit()]
  def ended_units(progress), do: units_with(progress, &complete?/1)

  defp units_with(progress, fun) do
    for {unit, files} <- progress.units, all_modules?(progress, files, fun), do: unit
  end

  defp complete?(counts), do: counts.finished >= max(counts.registered, counts.started)

  @doc """
  Tells whether a loaded module started without having been registered.

  ExUnit runs no such module, so its registrations are not being seen. Modules
  outside the units do not count: a test helper's register before the lane looks.
  """
  @spec missed_registration?(t()) :: boolean()
  def missed_registration?(progress) do
    not Enum.all?(progress.units, fn {_unit, files} ->
      all_modules?(progress, files, &(&1.registered > 0 or &1.started == 0))
    end)
  end

  @doc "Takes a finished unit out and tells what its files came to."
  @spec pop(t(), Store.unit()) :: {[outcome()], t()}
  def pop(progress, unit) do
    {files, units} = Map.pop!(progress.units, unit)
    {Enum.map(files, &outcome(progress, &1)), %{progress | units: units}}
  end

  defp outcome(progress, {path, modules}) do
    counts = Enum.map(modules, fn {module, _kind} -> counts(progress, module) end)
    kind = file_kind(Map.values(modules))

    %{
      path: path,
      passed?: not Enum.any?(counts, & &1.failed?),
      kind: kind,
      ms: duration(counts),
      tests: if(kind == :sync, do: tests(progress, Map.keys(modules)), else: [])
    }
  end

  # A test of a parameterized module counts once, with the sum of its runs.
  defp tests(progress, modules) do
    times =
      for module <- modules,
          {test, time} <- counts(progress, module).tests,
          reduce: %{},
          do: (times -> Map.update(times, Piece.test_name(module, test), time, &(&1 + time)))

    for {name, time} <- times, do: {name, round(time / 1000)}
  end

  defp duration([]), do: 0

  defp duration(counts) do
    time = counts |> Enum.map(& &1.time) |> Enum.sum()
    ms = round(System.convert_time_unit(time, :native, :microsecond) / 1000)

    if Enum.any?(counts, &(&1.finished > 0)) and
         Enum.all?(counts, &(&1.finished == &1.started)) and ms in 0..@longest_ms,
       do: ms
  end

  defp file_kind([]), do: nil
  defp file_kind(kinds), do: Enum.find([:grouped, :sync, :async], &(&1 in kinds))

  defp all_modules?(progress, files, fun) do
    Enum.all?(files, fn {_path, modules} ->
      Enum.all?(modules, fn {module, _kind} -> fun.(counts(progress, module)) end)
    end)
  end

  defp counts(progress, module), do: Map.get(progress.modules, module, @no_runs)

  defp update(progress, module, fun) do
    %{progress | modules: Map.put(progress.modules, module, fun.(counts(progress, module)))}
  end
end
