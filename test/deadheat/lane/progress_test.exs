defmodule Deadheat.Lane.ProgressTest do
  use ExUnit.Case, async: true

  alias Deadheat.Lane.Progress

  @batch {:batch, 0}

  test "all have started once each async module has started every run" do
    progress = load(%{A => :async, B => :async}, %{A => 2, B => 1})
    refute Progress.all_started?(progress)

    progress = progress |> Progress.started(A, 0) |> Progress.started(B, 0)
    refute Progress.all_started?(progress)
    assert Progress.all_started?(Progress.started(progress, A, 0))
  end

  test "sync and grouped modules never hold back demand but do have to finish" do
    progress = load(%{A => :sync, B => :grouped})
    assert Progress.all_started?(progress)
    assert Progress.finished_units(progress) == []
    assert Progress.ended_units(progress) == []
  end

  test "events may arrive before their unit" do
    progress =
      %Progress{}
      |> Progress.registered(A, 1, true)
      |> run(A, 0, 1)
      |> Progress.loaded(@batch, [{"a", %{A => :async}}])

    assert Progress.all_started?(progress)
    assert Progress.finished_units(progress) == [@batch]
  end

  test "a file without a test module is finished once loaded" do
    progress = load(%{})
    assert Progress.finished_units(progress) == [@batch]

    assert {[%{path: "a", passed?: true, kind: nil, ms: 0}], %{units: units}} =
             Progress.pop(progress, @batch)

    assert units == %{}
  end

  test "a module that never registered ends with the suite and has no duration" do
    progress = load(%{A => :async}, %{})
    assert Progress.all_started?(progress)
    assert Progress.finished_units(progress) == []
    assert Progress.ended_units(progress) == [@batch]
    assert {[%{passed?: true, kind: :async, ms: nil}], _} = Progress.pop(progress, @batch)
  end

  test "a loaded module that starts unregistered means registrations are missed" do
    progress = load(%{A => :async}, %{})
    refute Progress.missed_registration?(progress)
    assert Progress.missed_registration?(Progress.started(progress, A, 0))

    # A module that a test helper defines.
    refute Progress.missed_registration?(Progress.started(progress, Helper, 0))
  end

  test "two modules with one name in a file must both finish, and either can fail it" do
    # Each registers by itself.
    progress =
      %{A => :async}
      |> load(%{A => 1})
      |> Progress.registered(A, 1, true)
      |> Progress.started(A, ms(0))
      |> Progress.started(A, ms(0))
      |> Progress.finished(A, ms(10), false)

    assert Progress.finished_units(progress) == []

    progress = Progress.finished(progress, A, ms(20), true)
    assert Progress.finished_units(progress) == [@batch]
    assert {[%{passed?: false, ms: 30}], _} = Progress.pop(progress, @batch)
  end

  test "a module name in two units is failed in both" do
    progress =
      %{A => :async}
      |> load(%{A => 2})
      |> Progress.loaded({:batch, 1}, [{"b", %{A => :async}}])
      |> run(A, 0, 1)

    assert Progress.finished_units(progress) == []

    progress = progress |> Progress.started(A, 0) |> Progress.finished(A, 1, true)
    assert Progress.finished_units(progress) == [@batch, {:batch, 1}]
    assert {[%{passed?: false}], progress} = Progress.pop(progress, @batch)
    assert {[%{passed?: false}], _} = Progress.pop(progress, {:batch, 1})
  end

  test "a file's duration is the sum of its module runs, also when they overlap" do
    progress =
      %{A => :async}
      |> load(%{A => 2})
      |> Progress.started(A, ms(0))
      |> Progress.started(A, ms(10))
      |> Progress.finished(A, ms(50), false)
      |> Progress.finished(A, ms(100), false)

    assert {[%{ms: 140, passed?: true}], _} = Progress.pop(progress, @batch)
  end

  test "a duration that cannot be right is none" do
    now = ms(-576_460_751_759)

    for events <- [
          # An end without a start and a start without an end.
          &Progress.finished(&1, A, now, false),
          &(&1 |> run(A, now, now) |> Progress.started(A, now)),
          # Negative, and longer than a day.
          &run(&1, A, now, now - ms(1)),
          &run(&1, A, now, 0)
        ] do
      progress = events.(load(%{A => :async}))
      assert {[%{ms: nil}], _} = Progress.pop(progress, @batch)
    end
  end

  test "the tests of a sync file are timed under names that are unique in it" do
    progress =
      %{A => :sync, B => :async}
      |> load(%{A => 2, B => 1})
      |> Progress.finished(A, 0, false, x: 1_400, y: 0)
      |> Progress.finished(A, 0, false, x: 1_400, y: 0)
      |> Progress.finished(B, 0, false, x: 5_000)

    # A runs with two sets of parameters.
    assert {[%{tests: tests}], _} = Progress.pop(progress, @batch)
    assert Enum.sort(tests) == [{"A x", 3}, {"A y", 0}, {"B x", 5}]

    progress = %{A => :async} |> load() |> Progress.finished(A, 0, false, x: 1_000)
    assert {[%{tests: []}], _} = Progress.pop(progress, @batch)
  end

  test "one failed run fails the file" do
    progress =
      %{A => :async}
      |> load(%{A => 2})
      |> Progress.finished(A, 0, true)
      |> Progress.finished(A, 0, false)

    assert {[%{passed?: false}], _} = Progress.pop(progress, @batch)
  end

  test "a file is grouped before sync before async" do
    for {kinds, expected} <- [
          {[:async, :sync, :grouped], :grouped},
          {[:async, :sync], :sync},
          {[:async], :async}
        ] do
      modules = Map.new(kinds, &{&1, &1})
      assert {[%{kind: ^expected}], _} = Progress.pop(load(modules), @batch)
    end
  end

  # One file, whose modules have registered the given runs, by default one each.
  defp load(modules), do: load(modules, Map.new(modules, fn {module, _} -> {module, 1} end))

  defp load(modules, runs) do
    runs
    |> Enum.reduce(%Progress{}, fn {module, runs}, progress ->
      Progress.registered(progress, module, runs, modules[module] == :async)
    end)
    |> Progress.loaded(@batch, [{"a", modules}])
  end

  defp run(progress, module, from, to) do
    progress |> Progress.started(module, from) |> Progress.finished(module, to, false)
  end

  defp ms(ms), do: System.convert_time_unit(ms, :millisecond, :native)
end
