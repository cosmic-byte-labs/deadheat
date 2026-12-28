defmodule Deadheat.LanesTest do
  @moduledoc """
  Runs whole lanes as separate OS processes on the projects in `test/fixtures`,
  most of them on `suite`. Exclude with `--exclude integration`.
  """

  use ExUnit.Case, async: false

  import Deadheat.Test.Seed, only: [setup_suite: 1, hash: 2, holders: 2, set: 2, key: 2]

  alias Deadheat.Store
  alias Deadheat.Test.Seed
  alias Deadheat.Test.TLS

  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @project Path.expand("../fixtures/suite", __DIR__)
  @build Path.expand("../../_build/fixture", __DIR__)
  @cli Path.expand("../../cli", __DIR__)

  # Has test_paths: ["test", "integration"].
  @two_paths Path.expand("../fixtures/two_paths", __DIR__)
  @unit "test/unit_test.exs"
  @flow "integration/flow_test.exs"

  @umbrella Path.expand("../fixtures/umbrella", __DIR__)
  @one Path.join(@umbrella, "apps/one")

  @plain_a "test/plain_a_test.exs"
  @plain_b "test/plain_b_test.exs"
  @two_modules "test/nested/two_modules_test.exs"
  @parameterized "test/parameterized_test.exs"
  @failing "test/failing_test.exs"
  @failing_setup_all "test/failing_setup_all_test.exs"
  @no_module "test/no_module_test.exs"
  @sync "test/sync_test.exs"
  @grouped "test/grouped_test.exs"

  @batches [
    [@plain_a, @failing],
    [@two_modules],
    [@failing_setup_all],
    [@parameterized, @plain_b],
    [@no_module]
  ]

  @files List.flatten([@batches, @sync, @grouped])

  # Not matched by *_test.exs, like test/broken.exs. A test that plans them gives
  # its lane the same files.
  @unregistered_a "test/unregistered_a.exs"
  @unregistered_b "test/unregistered_b.exs"
  @tagged "test/tagged.exs"
  @warning "test/warning.exs"
  @same_name_twice "test/same_name_twice.exs"
  @same_name_a "test/same_name_a.exs"
  @same_name_b "test/same_name_b.exs"
  @registers_callback "test/registers_callback.exs"
  @killed "test/killed.exs"

  # One line for each run of each module in the fixture project.
  @every_run ~w[
               Suite.PlainATest Suite.PlainBTest Suite.TwoModulesTest.One Suite.TwoModulesTest.Two
               Suite.FailingTest Suite.FailingSetupAllTest Suite.GroupedTest Suite.SyncTest
               :no_module
             ] ++ for(n <- 1..3, do: "{Suite.ParameterizedTest, #{n}}")

  setup_all do
    # Once, so that the lanes do not all compile the project at the same time.
    for project <- [@project, @two_paths, @one] do
      {output, status} = mix(["compile"], %{}, project)
      assert status == 0, output
    end

    :ok
  end

  describe "pull mode" do
    @describetag :redis

    setup :setup_suite

    test "lanes share a plan and record what happened", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      durations = key(suite, "branch:feature/x:durations")
      failed = key(suite, "branch:feature/x:failed")

      Seed.run(conn, run_key,
        branch: "feature/x",
        batches: @batches,
        shares: [[@sync], [@grouped], []]
      )

      Redix.command!(conn, ["HSET", durations, @plain_a, "90000"])
      Redix.command!(conn, ["SADD", failed, @plain_a, "test/other_test.exs"])

      lanes = run_lanes(context, 3, %{"DEADHEAT_BRANCH" => "feature/x", "SUITE_FAIL" => "1"})

      assert hash(conn, key(run_key, "done")) == %{
               "b0" => "failed",
               "b1" => "passed",
               "b2" => "failed",
               "b3" => "passed",
               "b4" => "passed",
               "s1" => "passed",
               "s2" => "passed",
               "s3" => "passed"
             }

      assert_every_file_ran_once(context)

      # A lane fails exactly when it held a batch with a failing test.
      holders = holders(conn, run_key)
      failing = [holders["0"], holders["2"]]

      for {{output, status}, lane} <- Enum.with_index(lanes, 1) do
        batches = Enum.count(holders, fn {_, holder} -> holder == to_string(lane) end)
        noun = if batches == 1, do: "batch", else: "batches"
        assert output =~ "deadheat: lane #{lane}/3 (pull) ran #{batches} #{noun}, "
        assert status == if(to_string(lane) in failing, do: 2, else: 0), output
      end

      assert hash(conn, key(suite, "kinds")) == %{
               @plain_a => "async",
               @plain_b => "async",
               @two_modules => "async",
               @parameterized => "async",
               @failing => "async",
               @failing_setup_all => "async",
               @sync => "sync",
               @grouped => "grouped"
             }

      ms = Map.new(hash(conn, durations), fn {path, ms} -> {path, String.to_integer(ms)} end)
      assert Enum.sort(Map.keys(ms)) == Enum.sort(@files -- [@failing, @failing_setup_all])

      # 90000 is far more than double the measurement of 300 ms or more, so it is replaced.
      assert ms[@plain_a] in 300..3_000
      # Both modules sleep 100 ms, the three parameter sets 50, 100 and 150 ms.
      assert ms[@two_modules] in 200..1_500
      assert ms[@parameterized] in 300..1_500
      assert ms[@no_module] == 0

      assert hash(conn, key(suite, "durations")) == %{}

      assert set(conn, failed) ==
               Enum.sort([@failing, @failing_setup_all, "test/other_test.exs"])

      assert Redix.command!(conn, ["TTL", durations]) > 1_209_000
      assert Redix.command!(conn, ["TTL", failed]) > 1_209_000
    end

    @tag :tls
    test "lanes work with a store that speaks TLS", context do
      %{conn: conn, run_key: run_key} = context
      Seed.run(conn, run_key, batches: @batches, shares: [[@sync], [@grouped]])

      env = %{"DEADHEAT_BRANCH" => "main", "DEADHEAT_REDIS_URL" => TLS.url()}
      env = Map.merge(env, TLS.trust_env(TLS.authority()))
      lanes = run_lanes(context, 2, env)

      for {output, status} <- lanes, do: assert(status == 0, output)
      assert conn |> hash(key(run_key, "done")) |> Map.values() |> Enum.uniq() == ["passed"]
      assert map_size(hash(conn, key(run_key, "done"))) == 7
      assert_every_file_ran_once(context)
    end

    test "the trusted branch writes the suite's durations", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      Seed.run(conn, run_key, batches: @batches, shares: [[@grouped, @sync], []])
      Redix.command!(conn, ["HSET", key(suite, "durations"), @plain_a, "90000"])
      Redix.command!(conn, ["SADD", key(suite, "branch:main:failed"), @failing])

      lanes = run_lanes(context, 2, %{"DEADHEAT_BRANCH" => "main"})
      for {output, status} <- lanes, do: assert(status == 0, output)

      done = hash(conn, key(run_key, "done"))
      assert Enum.sort(Map.keys(done)) == ~w(b0 b1 b2 b3 b4 s1 s2)
      assert Enum.uniq(Map.values(done)) == ["passed"]
      assert_every_file_ran_once(context)

      durations = hash(conn, key(suite, "durations"))
      assert Enum.sort(Map.keys(durations)) == Enum.sort(@files)
      assert String.to_integer(durations[@plain_a]) in 300..3_000

      assert hash(conn, key(suite, "branch:main:durations")) == %{}
      assert set(conn, key(suite, "branch:main:failed")) == []
    end

    test "a file that does not compile fails the lane and leaves its batch open", context do
      %{conn: conn, run_key: run_key} = context
      Seed.run(conn, run_key, batches: [["test/broken.exs"]], shares: [[]])

      env = %{"DEADHEAT_BRANCH" => "main"}
      assert [{output, 1}] = run_lanes(context, 1, env, ["test/broken.exs"])
      assert output =~ "undefined variable"
      assert output =~ "deadheat: lane 1 failed: a test file could not be loaded"
      assert holders(conn, run_key) == %{"0" => "1"}
      assert hash(conn, key(run_key, "done")) == %{}
    end

    test "a planned file that is missing is named", context do
      %{conn: conn, run_key: run_key} = context
      # Start and the lane agree on the files, but the plan holds another one.
      Seed.run(conn, run_key, files: @files, batches: [["test/gone_test.exs"]], shares: [[]])

      assert [{output, 1}] = run_lanes(context, 1, %{"DEADHEAT_BRANCH" => "main"})
      assert output =~ "test/gone_test.exs is in the plan but does not exist in this checkout"
      refute output =~ "MatchError"
      assert hash(conn, key(run_key, "done")) == %{}
    end

    test "a store that lost the run's counter fails the lane", context do
      %{conn: conn, run_key: run_key} = context
      Seed.run(conn, run_key, batches: [[@plain_b]], shares: [[]])
      Redix.command!(conn, ["DEL", key(run_key, "next")])

      assert [{output, 1}] = run_lanes(context, 1, %{"DEADHEAT_BRANCH" => "main"}, [@plain_b])
      assert output =~ "deadheat: lane 1 failed: the store lost part of the run"
    end

    test "modules that never register do not hold up the lane", context do
      %{conn: conn, suite: suite, run_key: run_key} = context

      Seed.run(conn, run_key,
        batches: [[@unregistered_a], [@unregistered_b], [@plain_b]],
        shares: [[]]
      )

      files = [@unregistered_a, @unregistered_b, @plain_b]
      assert [{output, 0}] = run_lanes(context, 1, %{"DEADHEAT_BRANCH" => "main"}, files)
      assert output =~ "ran 3 batches, 3 files"

      assert hash(conn, key(run_key, "done")) ==
               %{"b0" => "passed", "b1" => "passed", "b2" => "passed", "s1" => "passed"}

      assert Map.keys(hash(conn, key(suite, "durations"))) == [@plain_b]
    end

    test "a module name used twice fails its files when either module fails", context do
      %{conn: conn, suite: suite, run_key: run_key} = context

      Seed.run(conn, run_key,
        batches: [[@same_name_twice], [@same_name_a], [@same_name_b], [@plain_b]],
        shares: [[]]
      )

      # The batches are loaded one by one, so the first of two modules has run
      # by the time that the second one is loaded or it waits for it.
      env = %{"DEADHEAT_BRANCH" => "main", "SUITE_FAIL" => "1"}
      files = [@same_name_twice, @same_name_a, @same_name_b, @plain_b]
      assert [{output, 2}] = run_lanes(context, 1, env, files)
      assert output =~ "Failed: 2 tests"

      done = hash(conn, key(run_key, "done"))
      assert %{"b0" => "failed", "b2" => "failed", "b3" => "passed"} = done
      failed = set(conn, key(suite, "branch:main:failed"))
      assert @same_name_twice in failed and @same_name_b in failed

      for {_path, ms} <- hash(conn, key(suite, "durations")) do
        assert String.to_integer(ms) in 0..60_000
      end
    end

    test "a batch whose tests are all excluded is done", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      Seed.run(conn, run_key, batches: [[@tagged], [@plain_b]], shares: [[@sync]])

      args = ["--exclude", "slow", @tagged, @plain_b, @sync]
      assert [{output, 0}] = run_lanes(context, 1, %{"DEADHEAT_BRANCH" => "main"}, args)
      assert output =~ "ran 2 batches, 3 files"
      refute output =~ "claimed batch"
      assert Enum.sort(runs(context)) == ["Suite.PlainBTest", "Suite.SyncTest"]

      assert hash(conn, key(run_key, "done")) ==
               %{"b0" => "passed", "b1" => "passed", "s1" => "passed"}

      assert Map.has_key?(hash(conn, key(suite, "durations")), @tagged)
    end

    test "--warnings-as-errors marks the batch with the warning failed", context do
      %{conn: conn, run_key: run_key} = context
      env = %{"DEADHEAT_BRANCH" => "main"}
      files = [@warning, @plain_b]

      Seed.run(conn, run_key, batches: [[@warning], [@plain_b]], shares: [[]])
      assert [{output, 1}] = run_lanes(context, 1, env, ["--warnings-as-errors" | files])
      assert output =~ ~s(variable "unused" is unused)
      assert output =~ "deadheat: test files gave warnings (--warnings-as-errors)"
      assert Enum.sort(runs(context)) == ["Suite.PlainBTest", "Suite.WarningTest"]

      assert hash(conn, key(run_key, "done")) ==
               %{"b0" => "failed", "b1" => "passed", "s1" => "passed"}
    end

    # Without leveling lane 1 would end 6 s after the others.
    test "lanes with one heavy sync file among their shares end together", context do
      %{conn: conn, run_key: run_key} = context
      project = napping_project(context.tmp_dir)
      naps = for n <- 1..36, do: nap(project, "nap_#{n}", 1000, true)
      heavy = nap(project, "heavy", 6000, false)
      {output, status} = mix(["compile"], %{}, project)
      assert status == 0, output

      Seed.run(conn, run_key,
        batches: Enum.map(naps, &[&1]),
        shares: [[heavy], [], []],
        shares_ms: [6000, 0, 0]
      )

      env = %{"DEADHEAT_BRANCH" => "main", "DEADHEAT_DEBUG" => "1"}
      lanes = run_lanes(context, 3, env, ["--max-cases", "2", heavy | naps], project)
      for {output, status} <- lanes, do: assert(status == 0, output)

      [{first, _} | _] = lanes
      # 2 other lanes x 6 s x 2 files at a time are 24 naps of 1 s.
      assert first =~ "left the rest to the other lanes"
      held = conn |> holders(run_key) |> Map.values() |> Enum.frequencies()
      assert held["1"] in 1..12

      ends =
        context
        |> runs()
        |> Enum.map(&(&1 |> String.split() |> Enum.map(fn n -> String.to_integer(n) end)))
        |> Enum.group_by(&hd/1, &List.last/1)
        |> Map.new(fn {lane, times} -> {lane, Enum.max(times)} end)

      assert map_size(ends) == 3
      {earliest, latest} = ends |> Map.values() |> Enum.min_max()
      assert latest - earliest < 3000, inspect(ends)
      # From the first file loaded to the last test ended, 6 s of naps and more.
      times = lane_times(conn, context.suite)
      assert length(times) == 3
      assert Enum.all?(times, &(&1 in 6000..20_000)), inspect(times)
      assert conn |> hash(key(run_key, "done")) |> map_size() == 36 + 3
    end

    test "the tests of a long sync file are spread over the lanes", context do
      %{conn: conn, suite: suite} = context
      project = napping_project(context.tmp_dir)
      file = long_file(project, ["slow", "old", "shared"])
      tests = key(suite, "tests:#{file}")
      durations = key(suite, "durations")
      env = %{"DEADHEAT_BRANCH" => "main"}
      include = ["--exclude", "slow", "--include", "slow"]

      # The first run knows nothing about the tests.
      Seed.run(conn, context.run_key, batches: [], shares: [[file], []], split_ms: 100)

      for {output, status} <- run_lanes(context, 2, env, ["--exclude", "slow"], project),
          do: assert(status == 0, output)

      slow = "Long.OneTest test slow"
      old = "Long.OneTest test old"
      loop = for i <- 1..3, do: "Long.OneTest test loop #{i}"
      both = ["Long.OneTest test shared", "Long.TwoTest test shared"]
      # Not "slow", as it is excluded.
      assert Enum.sort(Map.keys(hash(conn, tests))) == Enum.sort([old | loop] ++ both)
      assert %{^file => whole} = hash(conn, durations)

      # Between the runs one test is added and one removed. Lane 1 has the owner's
      # piece. Lane 2 has the tagged test, and no test of the second module.
      [loop_1, loop_2, loop_3] = loop
      long_file(project, ["slow", "new", "shared"])

      shares = [
        [{file, [old, loop_1, loop_3 | tl(both)], true}],
        [{file, [slow, loop_2, hd(both)], false}]
      ]

      second = %{context | run_key: "#{suite}:run:2"}
      Seed.run(conn, second.run_key, batches: [], shares: shares, split_ms: 100)
      File.rm!(log(context))
      fail = Map.put(env, "FAIL", "Long.OneTest test loop 2")

      [{output_1, 0}, {output_2, 2}] = run_lanes(second, 2, fail, include, project)

      lane_2 = ["2 #{slow}", "2 #{loop_2}", "2 #{hd(both)}", "2 setup_all Long.OneTest"]

      assert Enum.sort(runs(context)) ==
               Enum.sort(
                 # The second module runs with two sets of parameters.
                 lane_2 ++
                   ["1 #{loop_1}", "1 #{loop_3}", "1 Long.OneTest test new"] ++
                   ["1 setup_all Long.OneTest"] ++
                   List.duplicate("1 #{List.last(both)}", 2) ++
                   List.duplicate("1 setup_all Long.TwoTest", 2)
               )

      # ExUnit does not count the tests of the other lane, not even as excluded.
      assert output_1 =~ "Result: 5 passed\n"
      refute output_1 <> output_2 =~ "excluded"
      assert hash(conn, key(second.run_key, "done")) == %{"s1" => "passed", "s2" => "failed"}

      recorded = Map.keys(hash(conn, tests))
      assert "Long.OneTest test new" in recorded
      refute old in recorded
      refute slow in recorded

      # Run again, the lane has the same piece.
      File.rm!(log(context))

      {output, 0} =
        run_lane(second, 2, Map.put(env, "DEADHEAT_LANES", "2"), include, project)

      refute output =~ "excluded"
      assert Enum.sort(runs(context)) == Enum.sort(lane_2)
      assert hash(conn, key(second.run_key, "done")) == %{"s1" => "passed", "s2" => "passed"}
      assert slow in Map.keys(hash(conn, tests))
      assert hash(conn, durations) == %{file => whole}
    end

    test "a lane that ran all its work records its time, also with failed tests", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      files = [@plain_b, @failing, @sync]
      seed = &Seed.run(conn, &1, batches: [[@plain_b]], shares: [[@sync, @failing]])
      env = %{"DEADHEAT_BRANCH" => "main"}

      seed.(run_key)
      # The project's own limit would end the suite before the sync module.
      fail = Map.merge(env, %{"SUITE_FAIL" => "1", "SUITE_MAX_FAILURES" => "1"})
      assert [{_, 2}] = run_lanes(context, 1, fail, files)
      assert Enum.sort(runs(context)) == ~w[Suite.FailingTest Suite.PlainBTest Suite.SyncTest]
      assert [ms] = lane_times(conn, suite)
      assert ms in 1..20_000

      # Run again it passes, but without the batch that had passed.
      Redix.command!(conn, ["DEL", key(suite, "lane_ms")])
      assert [{_, 0}] = run_lanes(context, 1, env, files)
      assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "s1" => "passed"}
      assert lane_times(conn, suite) == nil

      # What an after_suite callback does comes later.
      second = %{context | run_key: "#{suite}:run:2"}
      seed.(second.run_key)
      assert [{_, 1}] = run_lanes(second, 1, Map.put(env, "SUITE_CALLBACK", "raise"), files)
      assert [ms] = lane_times(conn, suite)
      assert ms in 1..20_000
    end

    test "a lane does not come back for the batches it left, another lane runs them", context do
      %{conn: conn, run_key: run_key} = context
      batches = [[@plain_a], [@two_modules], [@plain_b]]
      # Lane 2 has 2 s to fill, which takes the last two batches of 1 s each.
      Seed.run(conn, run_key, batches: batches, shares: [[@sync], []], shares_ms: [2000, 0])

      env = %{"DEADHEAT_BRANCH" => "main", "DEADHEAT_LANES" => "2", "DEADHEAT_DEBUG" => "1"}
      args = ["--max-cases", "1", @sync | List.flatten(batches)]

      # Lane 2 has not started when lane 1 ends, nor when lane 1 is run again. All that
      # lane 1 had to do has passed by then, so it runs nothing.
      for claims <- [
            ["claimed batch 0", "left the rest to the other lanes"],
            ["left the rest to the other lanes"]
          ] do
        assert {output, 0} = run_lane(context, 1, env, args)
        assert claims(output) == claims
        assert [_] = Regex.scan(~r/^Finished in /m, output)
        assert [_] = Regex.scan(~r/^after_suite: /m, output)
        assert holders(conn, run_key) == %{"0" => "1"}
        assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "s1" => "passed"}
        assert Enum.sort(runs(context)) == ["Suite.PlainATest", "Suite.SyncTest"]
      end

      assert {output, 0} = run_lane(context, 2, env, args)
      assert claims(output) == ["claimed batch 1", "claimed batch 2", "no batch left"]
      assert holders(conn, run_key) == %{"0" => "1", "1" => "2", "2" => "2"}

      # All that `deadheat check` asks for.
      done = Map.new(~w(b0 b1 b2 s1 s2), &{&1, "passed"})
      assert hash(conn, key(run_key, "done")) == done
    end

    test "callbacks that test files register wait until the lane's work is recorded", context do
      %{conn: conn, run_key: run_key} = context
      Seed.run(conn, run_key, batches: [[@plain_b]], shares: [[@registers_callback]])
      files = [@registers_callback, @plain_b]

      env = %{"DEADHEAT_BRANCH" => "main", "SUITE_FILE_CALLBACK" => "raise"}
      assert [{output, 1}] = run_lanes(context, 1, env, files)
      assert output =~ "** (RuntimeError) raised in a test file"
      assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "s1" => "failed"}

      assert [{output, 0}] = run_lanes(context, 1, %{"DEADHEAT_BRANCH" => "main"}, files)
      # Last registered, first run.
      assert [_, "1 tests\ncallback before" <> _] = String.split(output, "from a test file: ")
      assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "s1" => "passed"}
    end

    test "an after_suite callback that fails leaves the lane's work done", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      batches = [[@plain_b], [@unregistered_a]]
      files = [@plain_b, @unregistered_a, @grouped]
      Redix.command!(conn, ["SADD", key(suite, "branch:main:failed"), @grouped])

      for how <- ["throw", "exit", "exit normally", "halt", "raise"] do
        for name <- ~w(meta plan shares next holders done),
            do: Redix.command!(conn, ["DEL", key(run_key, name)])

        Redix.command!(conn, ["DEL", key(suite, "durations")])
        Seed.run(conn, run_key, batches: batches, shares: [[@grouped]])

        env = %{"DEADHEAT_BRANCH" => "main", "SUITE_CALLBACK" => how}
        [{output, status}] = run_lanes(context, 1, env, files)
        # Nothing can change the status of a VM that is halted.
        assert status == if(how == "halt", do: 0, else: 1), output
        assert output =~ "callback before the failing one"
        refute output =~ "after_suite: "

        assert hash(conn, key(run_key, "done")) ==
                 %{"b0" => "passed", "b1" => "passed", "s1" => "failed"}

        assert Enum.sort(Map.keys(hash(conn, key(suite, "durations")))) == [@grouped, @plain_b]
        assert set(conn, key(suite, "branch:main:failed")) == []
      end

      # The lane is run again and nothing is wrong this time.
      assert [{output, 0}] = run_lanes(context, 1, %{"DEADHEAT_BRANCH" => "main"}, files)
      assert output =~ "after_suite: 1 tests, 0 failed"

      assert hash(conn, key(run_key, "done")) ==
               %{"b0" => "passed", "b1" => "passed", "s1" => "passed"}
    end

    test "a callback that raises after failed tests ends the lane as mix test ends", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      Seed.run(conn, run_key, batches: [[@plain_b]], shares: [[@sync, @failing]])

      files = [@plain_b, @sync, @failing]
      env = %{"SUITE_FAIL" => "1", "SUITE_CALLBACK" => "raise", "SUITE_LOG" => log(context)}
      lane_env = Map.put(env, "DEADHEAT_BRANCH", "main")

      outputs = [
        mix(["test" | files], Map.put(env, "DEADHEAT_MODE", "static"), @project),
        hd(run_lanes(context, 1, lane_env, files))
      ]

      for {output, status} <- outputs do
        assert status == 1, output
        assert output =~ "Failed: 1 test"
        assert output =~ "callback before the failing one"
        assert output =~ "an exception was raised:\n    ** (RuntimeError) residue found"
        assert output =~ "test/test_helper.exs:"
        refute output =~ "after_suite: "
      end

      assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "s1" => "failed"}
      assert Enum.sort(Map.keys(hash(conn, key(suite, "durations")))) == [@plain_b, @sync]
      assert set(conn, key(suite, "branch:main:failed")) == [@failing]
    end

    test "a module that never finishes fails the lane, whatever the callbacks do", context do
      %{conn: conn, run_key: run_key} = context
      files = [@killed, @plain_b, @grouped]

      for how <- [nil, "raise", "exit normally"] do
        for name <- ~w(meta plan shares next holders done),
            do: Redix.command!(conn, ["DEL", key(run_key, name)])

        Seed.run(conn, run_key, batches: [[@killed], [@plain_b]], shares: [[@grouped]])
        env = %{"DEADHEAT_BRANCH" => "main", "SUITE_CALLBACK" => how}
        assert [{output, 1}] = run_lanes(context, 1, env, files)
        assert output =~ "callback before the failing one"
        assert output =~ "after_suite: " == (how == nil)

        assert output =~ "an exception was raised:\n    ** (RuntimeError) residue" ==
                 (how == "raise")

        assert output =~
                 "deadheat: lane 1 failed: the suite ended before every test module had " <>
                   "finished: batch 0"

        assert hash(conn, key(run_key, "done")) == %{"b1" => "passed", "s1" => "failed"}
        assert hash(conn, key(run_key, "lane_ms")) == %{}
      end
    end

    test "DEADHEAT_DEBUG prints each claim", context do
      %{conn: conn, run_key: run_key} = context
      Seed.run(conn, run_key, batches: [[@plain_a, @plain_b]], shares: [[]])
      env = %{"DEADHEAT_BRANCH" => "main", "DEADHEAT_DEBUG" => "1"}
      assert [{output, 0}] = run_lanes(context, 1, env, [@plain_a, @plain_b])

      ending = ~S"waited \d+ ms, \d+ active tasks on \d+ schedulers\n"
      start = ~S"deadheat: lane 1 at \d+\.\d s: "
      assert output =~ ~r/#{start}claimed batch 0, files: 2, predicted 1000 ms, #{ending}/
      assert [_] = Regex.scan(~r/#{start}no batch left, #{ending}/, output)
    end

    test "a lane that finds other files than were planned claims nothing", context do
      %{conn: conn, run_key: run_key} = context
      # As when start ran on a checkout without the other test files.
      Seed.run(conn, run_key, batches: [[@plain_a]], shares: [[@plain_b]])

      assert [{output, 1}] = run_lanes(context, 1, %{"DEADHEAT_BRANCH" => "main"})
      assert output =~ "deadheat: lane 1 failed: deadheat start planned other test files"
      assert output =~ "(2 planned, 9 found)"
      assert holders(conn, run_key) == %{}
      assert hash(conn, key(run_key, "done")) == %{}
      refute File.exists?(log(context))
    end

    test "a second test path is not left out", context do
      %{conn: conn, run_key: run_key} = context
      env = %{"DEADHEAT_BRANCH" => "main"}

      # What start plans when it is given no patterns.
      Seed.run(conn, run_key, batches: [[@unit]], shares: [[]])
      assert [{output, 1}] = run_lanes(context, 1, env, [], @two_paths)
      assert_names_left_out(output)
      assert holders(conn, run_key) == %{}

      # The patterns were given to the lane only.
      patterns = ["{test,integration}/**/*_test.exs"]
      assert [{output, 1}] = run_lanes(context, 1, env, patterns, @two_paths)
      assert output =~ "(1 planned, 2 found)"
      assert holders(conn, run_key) == %{}
      refute File.exists?(log(context))

      # They were given to both.
      Redix.command!(conn, ["DEL", key(run_key, "plan")])
      Seed.run(conn, run_key, batches: [[@unit], [@flow]], shares: [[]])
      assert [{output, 0}] = run_lanes(context, 1, env, patterns, @two_paths)
      assert output =~ "ran 2 batches, 2 files"
      assert Enum.sort(runs(context)) == ["TwoPaths.FlowTest", "TwoPaths.UnitTest"]
    end
  end

  describe "a lane that is run again" do
    @describetag :redis
    # The first check may have to build the program.
    @describetag timeout: 600_000

    setup :setup_suite

    test "repeats only the batch that failed", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      batches = [[@plain_b], [@failing, @plain_a], [@no_module]]
      files = [@sync | List.flatten(batches)]
      failed = key(suite, "branch:main:failed")
      Seed.run(conn, run_key, batches: batches, shares: [[@sync]])
      env = %{"DEADHEAT_BRANCH" => "main", "DEADHEAT_DEBUG" => "1"}

      assert [{_, 2}] = run_lanes(context, 1, Map.put(env, "SUITE_FAIL", "1"), files)

      assert hash(conn, key(run_key, "done")) ==
               %{"b0" => "passed", "b1" => "failed", "b2" => "passed", "s1" => "passed"}

      assert set(conn, failed) == [@failing]
      refute Map.has_key?(hash(conn, key(suite, "durations")), @failing)

      assert {report, 1} = check(context)
      assert report =~ "3 batches: 1 failed, 0 not done\n  1 fixed share: 0 failed, 0 not done"
      assert report =~ "batch 1, failed in lane 1:\n    #{@failing}\n    #{@plain_a}\n"

      # So that a second time would show.
      for key <- [key(suite, "lane_ms"), key(run_key, "lane_ms")],
          do: assert(Redix.command!(conn, ["DEL", key]) == 1)

      File.rm!(log(context))
      assert [{output, 0}] = run_lanes(context, 1, env, files)
      assert claims(output) == ["repeats batch 1", "no batch left"]
      assert output =~ "ran 1 batch, 2 files"
      assert output =~ "after_suite: 3 tests, 0 failed"
      assert Enum.sort(runs(context)) == ["Suite.FailingTest", "Suite.PlainATest"]

      assert hash(conn, key(run_key, "done")) == Map.new(~w(b0 b1 b2 s1), &{&1, "passed"})
      assert set(conn, failed) == []
      assert Map.has_key?(hash(conn, key(suite, "durations")), @failing)
      assert hash(conn, key(run_key, "lane_ms")) == %{}
      assert lane_times(conn, suite) == nil

      assert {report, 0} = check(context)
      assert report =~ "is complete: 3 batches and 1 fixed share passed"
    end

    test "runs what it had claimed when it died, then what nobody claimed", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      batches = [[@plain_a], [@plain_b], [@two_modules]]
      files = [@sync, @grouped | List.flatten(batches)]
      Seed.run(conn, run_key, batches: batches, shares: [[@sync], [@grouped]])

      # Each lane died with a batch.
      for {lane, index} <- [{1, 0}, {2, 1}],
          do: assert({:ok, {:batch, ^index, _}} = Store.claim(conn, run_key, lane, 3))

      env = %{"DEADHEAT_BRANCH" => "main", "DEADHEAT_LANES" => "2", "DEADHEAT_DEBUG" => "1"}
      assert {output, 0} = run_lane(context, 1, env, files)
      assert claims(output) == ["repeats batch 0", "claimed batch 2", "no batch left"]

      assert Enum.sort(runs(context)) ==
               ~w[Suite.PlainATest Suite.SyncTest Suite.TwoModulesTest.One Suite.TwoModulesTest.Two]

      # The batch of the other lane stays with it.
      assert {report, 1} = check(context)
      assert report =~ "3 batches: 0 failed, 1 not done\n  2 fixed shares: 0 failed, 1 not done"
      assert report =~ "batch 1, claimed by lane 2 but never finished"

      File.rm!(log(context))
      assert {output, 0} = run_lane(context, 2, env, files)
      assert claims(output) == ["repeats batch 1", "no batch left"]
      assert Enum.sort(runs(context)) == ["Suite.GroupedTest", "Suite.PlainBTest"]

      assert {_report, 0} = check(context)
      assert hash(conn, key(run_key, "lane_ms")) == %{}
      assert lane_times(conn, suite) == nil
    end

    test "leaves a batch failed that fails again", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      Seed.run(conn, run_key, batches: [[@plain_b], [@failing]], shares: [[]])
      env = %{"DEADHEAT_BRANCH" => "main", "SUITE_FAIL" => "1"}

      for expected <- [["Suite.FailingTest", "Suite.PlainBTest"], ["Suite.FailingTest"]] do
        assert [{_, 2}] = run_lanes(context, 1, env, [@plain_b, @failing])
        assert Enum.sort(runs(context)) == expected
        File.rm!(log(context))

        assert hash(conn, key(run_key, "done")) ==
                 %{"b0" => "passed", "b1" => "failed", "s1" => "passed"}

        assert set(conn, key(suite, "branch:main:failed")) == [@failing]
        assert {report, 1} = check(context)
        assert report =~ "batch 1, failed in lane 1"
      end
    end

    test "repeats only the share when that failed", context do
      %{conn: conn, suite: suite, run_key: run_key} = context
      files = [@plain_b, @sync, @failing]
      Seed.run(conn, run_key, batches: [[@plain_b]], shares: [[@sync, @failing]])
      env = %{"DEADHEAT_BRANCH" => "main"}

      assert [{_, 2}] = run_lanes(context, 1, Map.put(env, "SUITE_FAIL", "1"), files)
      assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "s1" => "failed"}
      assert {report, 1} = check(context)
      assert report =~ "the fixed share of lane 1, failed"

      File.rm!(log(context))
      assert [{output, 0}] = run_lanes(context, 1, env, files)
      assert output =~ "ran 0 batches, 2 files"
      assert Enum.sort(runs(context)) == ["Suite.FailingTest", "Suite.SyncTest"]
      assert set(conn, key(suite, "branch:main:failed")) == []
      assert {_report, 0} = check(context)
    end
  end

  test "static mode does not leave out a second test path", context do
    env = %{"DEADHEAT_MODE" => "static"}
    assert [{output, 1}] = run_lanes(context, 1, env, [], @two_paths)
    assert_names_left_out(output)
    refute File.exists?(log(context))

    patterns = ["test/**/*_test.exs", "integration/**/*_test.exs"]
    assert [{output, 0}] = run_lanes(context, 1, env, patterns, @two_paths)
    assert output =~ "ran 0 batches, 2 files"
    assert Enum.sort(runs(context)) == ["TwoPaths.FlowTest", "TwoPaths.UnitTest"]
  end

  test "an umbrella project runs one application at a time", context do
    env = %{"DEADHEAT_MODE" => "static"}

    for args <- [[], ["apps/one/test/one_test.exs"]] do
      assert [{output, 1}] = run_lanes(context, 1, env, args, @umbrella)
      assert output =~ "deadheat: this is the root of an umbrella project."
      assert output =~ ~s("mix deadheat.test" in the directory of each application)
    end

    refute File.exists?(log(context))

    assert [{output, 0}] = run_lanes(context, 1, env, [], @one)
    assert output =~ "ran 0 batches, 1 file\n"
    assert runs(context) == ["One.OneTest"]
  end

  test "the test helper's excludes stay unless a test is included", context do
    env = %{"DEADHEAT_MODE" => "static"}
    assert [{_output, 0}] = run_lanes(context, 1, env, ["--exclude", "other"], @one)
    assert runs(context) == ["One.OneTest"]

    assert [{_output, 0}] = run_lanes(context, 1, env, ["--only", "slow"], @one)
    assert Enum.sort(runs(context)) == [":one_slow", "One.OneTest"]
  end

  test "static mode chooses tests as mix test does", context do
    env = %{"DEADHEAT_MODE" => "static"}
    files = [@tagged, @plain_b]

    for {args, expected} <- [
          {["--only", "ci"], [":tagged_ci", ":tagged_setup_all"]},
          {["--exclude", "slow", "--include", "ci"],
           [":tagged_ci", ":tagged_setup_all", "Suite.PlainBTest"]}
        ] do
      assert [{_output, 0}] = run_lanes(context, 1, env, args ++ files)
      assert Enum.sort(runs(context)) == expected
      File.rm!(log(context))
    end

    assert [{output, 0}] = run_lanes(context, 1, env, ["--only", "nothing" | files])
    assert output =~ "excluded"
    refute File.exists?(log(context))
  end

  test "static mode takes --warnings-as-errors", context do
    env = %{"DEADHEAT_MODE" => "static", "SUITE_FAIL" => "1"}
    strict = "--warnings-as-errors"
    assert [{_output, 0}] = run_lanes(context, 1, env, [@warning])
    assert [{_output, 0}] = run_lanes(context, 1, env, [strict, @plain_b])
    assert [{_output, 1}] = run_lanes(context, 1, env, [strict, @warning])
    assert [{_output, 3}] = run_lanes(context, 1, env, [strict, @warning, @failing])
  end

  test "static mode splits every file over the lanes without a store", context do
    outputs = run_lanes(context, 2, %{"DEADHEAT_MODE" => "static", "SUITE_FAIL" => "1"})
    assert_every_file_ran_once(context)

    files =
      for {output, _} <- outputs do
        [_, files] = Regex.run(~r/\(static\) ran 0 batches, (\d+) files/, output)
        String.to_integer(files)
      end

    assert files == [5, 4]

    # The failing files belong to these lanes by the hash of their paths.
    expected =
      for lane <- 1..2 do
        lane_files = Deadheat.Static.files(@files, lane, 2)
        if @failing in lane_files or @failing_setup_all in lane_files, do: 2, else: 0
      end

    assert Enum.map(outputs, &elem(&1, 1)) == expected
  end

  test "static mode takes the patterns and the file list of deadheat start", context do
    env = %{"DEADHEAT_MODE" => "static"}

    assert [{output, 0}] = run_lanes(context, 1, env, ["test/plain_*_test.exs"])
    assert output =~ "ran 0 batches, 2 files"

    list = Path.join(context.tmp_dir, "list")
    File.write!(list, "#{@plain_a}\r\n")
    assert [{output, 0}] = run_lanes(context, 1, env, ["--files-from", list])
    assert output =~ "ran 0 batches, 1 file\n"

    assert [{output, 1}] = run_lanes(context, 1, env, ["spec/*_test.exs"])
    assert output =~ ~s(no file matches the pattern "spec/*_test.exs" in #{@project})

    for flag <- ["--stale", "--partitions=2", "--no-compile"] do
      assert [{output, 1}] = run_lanes(context, 1, env, [flag])
      assert output =~ "deadheat: the option #{hd(String.split(flag, "="))} is not supported"
    end

    assert [{output, 1}] = run_lanes(context, 1, env, ["--seed", "x"])
    assert output =~ "--seed : Expected type integer"
  end

  # Runs the lanes at the same time and returns their output and exit status.
  defp run_lanes(context, count, env, args \\ [], project \\ @project) do
    env = Map.merge(%{"DEADHEAT_LANES" => to_string(count)}, env)

    1..count
    |> Enum.map(&Task.async(fn -> run_lane(context, &1, env, args, project) end))
    |> Task.await_many(120_000)
  end

  defp run_lane(context, lane, env, args, project \\ @project) do
    env =
      Map.merge(
        %{
          "DEADHEAT_MODE" => "pull",
          "DEADHEAT_LANE" => to_string(lane),
          "DEADHEAT_REDIS_URL" => System.get_env("DEADHEAT_TEST_REDIS_URL"),
          "DEADHEAT_RUN_KEY" => context[:run_key],
          "DEADHEAT_SUITE" => context[:suite],
          "SUITE_LOG" => log(context)
        },
        env
      )

    mix(["deadheat.test" | args], env, project)
  end

  # Runs `deadheat check`. Cargo builds the program when it is not up to date.
  defp check(context) do
    args = ["run", "--quiet", "--locked", "--", "check", "--mode", "pull"]
    args = args ++ ["--run-key", context.run_key, "--redis-url", Seed.url()]
    System.cmd("cargo", args, cd: @cli, env: outer_settings(), stderr_to_stdout: true)
  end

  defp lane_times(conn, suite) do
    json = Redix.command!(conn, ["GET", key(suite, "lane_ms")])
    json && JSON.decode!(json)
  end

  # What each line of DEADHEAT_DEBUG says about the claim.
  defp claims(output) do
    ~r/deadheat: lane \d+ at [\d.]+ s: ([^,]+),/
    |> Regex.scan(output, capture: :all_but_first)
    |> List.flatten()
  end

  # `nil` unsets a variable, so nothing leaks in from the machine running this.
  defp outer_settings,
    do: for({name, _} <- System.get_env(), name =~ ~r/^(DEADHEAT|GITHUB)_/, do: {name, nil})

  defp mix(args, env, project) do
    env =
      outer_settings()
      |> Map.new()
      |> Map.merge(%{"MIX_ENV" => "test", "MIX_BUILD_PATH" => build(project)})
      |> Map.merge(env)

    System.cmd("mix", args, cd: project, env: Map.to_list(env), stderr_to_stdout: true)
  end

  # A project like the fixture, but without test files. Its lanes start together:
  # they share a build directory, whose lock lets them through one by one. On a busy
  # machine that takes seconds, in which the first lanes claim what the last one is
  # expected to claim. So each waits in the test helper, past the lock, for the others.
  defp napping_project(tmp_dir) do
    project = Path.join(tmp_dir, "naps")
    File.mkdir_p!(Path.join(project, "test"))
    mix_exs = File.read!(Path.join(@project, "mix.exs"))
    root = Path.expand("../..", __DIR__)
    File.write!(Path.join(project, "mix.exs"), String.replace(mix_exs, "../../..", root))

    File.write!(Path.join(project, "test/test_helper.exs"), """
    lanes = String.to_integer(System.fetch_env!("DEADHEAT_LANES"))
    # Before run_lanes/5 gives up, so that no lane waits on when another has failed.
    deadline = System.monotonic_time(:second) + 100
    File.touch!("ready_" <> System.fetch_env!("DEADHEAT_LANE"))

    wait = fn wait ->
      ready = length(Path.wildcard("ready_*"))
      if System.monotonic_time(:second) > deadline, do: raise("only \#{ready} lanes started")

      if ready < lanes do
        Process.sleep(10)
        wait.(wait)
      end
    end

    wait.(wait)
    ExUnit.start()
    """)

    project
  end

  # Adds a test file that sleeps, then logs its lane and the time. Returns its path.
  defp nap(project, name, ms, async?) do
    path = "test/#{name}_test.exs"

    File.write!(Path.join(project, path), """
    defmodule #{Macro.camelize(name)}Test do
      use ExUnit.Case, async: #{async?}

      test "naps" do
        Process.sleep(#{ms})
        line = [System.fetch_env!("DEADHEAT_LANE"), " ", to_string(System.os_time(:millisecond))]
        File.write!(System.fetch_env!("SUITE_LOG"), [line, "\\n"], [:append])
      end
    end
    """)

    path
  end

  # Writes a sync file with two modules, whose tests log their lane and name.
  # `names` are the tests of the first module, of which "slow" is tagged as well.
  defp long_file(project, names) do
    path = "test/long_test.exs"

    tests =
      Enum.map_join(names, "\n", fn name ->
        tag = if name == "slow", do: "@tag :slow\n"
        ~s(#{tag}test "#{name}", context, do: run(context\))
      end)

    File.write!(
      Path.join(project, path),
      ~S'''
      defmodule Long.Case do
        use ExUnit.CaseTemplate

        using do
          quote do
            import Long.Case

            setup_all %{module: module}, do: log("setup_all #{inspect(module)}")
          end
        end

        def log(line) do
          line = [System.fetch_env!("DEADHEAT_LANE"), " ", line, "\n"]
          File.write!(System.fetch_env!("SUITE_LOG"), line, [:append])
        end

        def run(%{module: module, test: test}) do
          name = "#{inspect(module)} #{test}"
          log(name)
          Process.sleep(30)
          assert System.get_env("FAIL") != name
        end
      end
      ''' <>
        """

        defmodule Long.OneTest do
          use Long.Case, async: false

          #{tests}

          describe "loop" do
            for i <- 1..3 do
              test to_string(i), context, do: run(context)
            end
          end
        end

        defmodule Long.TwoTest do
          use Long.Case, async: false, parameterize: [%{p: 1}, %{p: 2}]

          test "shared", context, do: run(context)
        end
        """
    )

    path
  end

  defp build(project), do: Path.join(@build, Path.basename(project))

  defp log(context), do: Path.join(context.tmp_dir, "ran.log")

  defp runs(context), do: context |> log() |> File.read!() |> String.split("\n", trim: true)

  defp assert_every_file_ran_once(context) do
    assert Enum.sort(runs(context)) == Enum.sort(@every_run)
  end

  defp assert_names_left_out(output) do
    assert output =~ ~s(only "mix test" runs:\n    #{@flow}\n  Give "deadheat start")
  end
end
