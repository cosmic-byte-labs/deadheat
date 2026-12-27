defmodule Deadheat.Lane.TrackerTest do
  use ExUnit.Case, async: true

  import Deadheat.Test.Seed, only: [setup_suite: 1, hash: 2, set: 2, key: 2]

  alias Deadheat.Config
  alias Deadheat.Lane.Tracker
  alias Deadheat.Store
  alias Deadheat.Test.Seed

  @moduletag :redis

  @unsplit %{ms: 30_000, pieces: %{}}

  setup :setup_suite

  setup %{conn: conn, suite: suite, run_key: run_key} do
    Seed.run(conn, run_key, batches: [["a"], ["b"]], shares: [[]])
    for _ <- 1..2, do: {:ok, {:batch, _, _}} = Store.claim(conn, run_key, 1, 2)

    {:ok, store} = Store.connect(Seed.url())

    config = %Config{
      mode: :pull,
      lane: 1,
      lanes: 1,
      run_key: run_key,
      suite: suite,
      branch: "main",
      trusted?: true
    }

    {:ok, tracker} = Tracker.start_link(store, config, @unsplit)
    %{store: store, tracker: tracker, config: config}
  end

  test "asks for more only when every loaded module has started", %{tracker: tracker} do
    assert await_started(tracker) == :ok

    load(tracker, 0, "a", A)
    demand = Task.async(fn -> await_started(tracker) end)
    assert Task.yield(demand, 100) == nil

    Tracker.module_started(tracker, A, 0)
    assert Task.await(demand) == :ok
  end

  test "asks for more only when a core is idle, but does not wait forever", context do
    %{tracker: tracker} = context
    busy = for _ <- 0..System.schedulers_online(), do: spawn_link(&spin/0)

    demand = Task.async(fn -> Tracker.await_demand(tracker, 60_000) end)
    assert Task.yield(demand, 300) == nil
    assert Tracker.await_demand(tracker, 200) == :ok
    assert Task.yield(demand, 0) == nil

    for pid <- busy do
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end

    assert Task.await(demand, 30_000) == :ok
  end

  test "marks a batch done as soon as it finishes, the share only at the end", context do
    %{tracker: tracker, conn: conn, run_key: run_key} = context
    done = key(run_key, "done")

    Tracker.loaded(tracker, {:share, 1}, [])
    load(tracker, 0, "a", A)
    finish_module(tracker, A)
    assert await_started(tracker) == :ok
    assert hash(conn, done) == %{"b0" => "passed"}

    assert Tracker.finish(tracker) == :ok
    assert hash(conn, done) == %{"b0" => "passed", "s1" => "failed"}
    assert Tracker.confirm_share(tracker) == :ok
    assert hash(conn, done) == %{"b0" => "passed", "s1" => "passed"}
  end

  test "a share that failed or was rejected stays failed", context do
    %{store: store, config: config, conn: conn, run_key: run_key} = context

    for {failed?, reject?} <- [{true, false}, {false, true}] do
      {:ok, tracker} = Tracker.start_link(store, config, @unsplit)
      Tracker.registered(tracker, A, 1, false)
      Tracker.loaded(tracker, {:share, 1}, [{"a", %{A => :sync}}], reject?)
      Tracker.module_started(tracker, A, 0)
      Tracker.module_finished(tracker, A, 0, failed?)

      assert Tracker.finish(tracker) == :ok
      assert Tracker.confirm_share(tracker) == :ok
      assert hash(conn, key(run_key, "done")) == %{"s1" => "failed"}
    end
  end

  test "a rejected batch is failed, but its files are not", context do
    %{tracker: tracker, conn: conn, run_key: run_key, suite: suite} = context
    Tracker.registered(tracker, A, 1, true)
    Tracker.loaded(tracker, {:batch, 0}, [{"a", %{A => :async}}], true)
    finish_module(tracker, A)

    assert Tracker.finish(tracker) == :ok
    assert hash(conn, key(run_key, "done")) == %{"b0" => "failed"}
    assert hash(conn, key(suite, "durations")) == %{"a" => "0"}
    assert set(conn, key(suite, "branch:main:failed")) == []
  end

  test "writes no history when done is refused", context do
    %{tracker: tracker, conn: conn, run_key: run_key, suite: suite} = context
    Redix.command!(conn, ["HSET", key(run_key, "holders"), "0", "2"])

    load(tracker, 0, "a", A)
    finish_module(tracker, A)
    assert Tracker.finish(tracker) == :ok
    assert hash(conn, key(run_key, "done")) == %{}
    assert hash(conn, key(suite, "durations")) == %{}
    assert hash(conn, key(suite, "kinds")) == %{}
  end

  test "batches of modules that never registered ask for more and pass at the end", context do
    %{tracker: tracker, conn: conn, run_key: run_key, suite: suite} = context
    Tracker.loaded(tracker, {:batch, 0}, [{"a", %{A => :async}}])
    Tracker.loaded(tracker, {:batch, 1}, [{"b", %{B => :async}}])

    assert await_started(tracker) == :ok
    assert hash(conn, key(run_key, "done")) == %{}

    assert Tracker.finish(tracker) == :ok
    assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "b1" => "passed"}
    assert hash(conn, key(suite, "durations")) == %{}
  end

  test "fails and marks nothing when registrations are not seen", context do
    %{tracker: tracker, conn: conn, run_key: run_key} = context
    Tracker.loaded(tracker, {:batch, 0}, [{"a", %{A => :async}}])
    Tracker.loaded(tracker, {:batch, 1}, [{"b", %{B => :async}}])
    finish_module(tracker, A)

    assert Tracker.finish(tracker) == {:error, :missed_registration}
    assert hash(conn, key(run_key, "done")) == %{}
  end

  test "a lane that is not trusted writes its branch's durations", context do
    %{store: store, config: config, conn: conn, suite: suite} = context
    {:ok, tracker} = Tracker.start_link(store, %{config | trusted?: false}, @unsplit)
    load(tracker, 0, "a", A)
    finish_module(tracker, A)
    assert Tracker.finish(tracker) == :ok

    assert hash(conn, key(suite, "durations")) == %{}
    assert hash(conn, key(suite, "branch:main:durations")) == %{"a" => "0"}
  end

  test "times the tests of a sync file only when they are long together", context do
    %{conn: conn, suite: suite} = context
    long = key(suite, "tests:long")
    short = key(suite, "tests:short")
    for key <- [long, short], do: Redix.command!(conn, ["HSET", key, "A old", "1"])

    tracker =
      run_share(context, %{ms: 100, pieces: %{}}, %{"long" => A, "short" => B}, fn
        A -> [x: 60_000, y: 41_000]
        B -> [x: 60_000, y: 40_000]
      end)

    assert Tracker.finish(tracker) == :ok
    assert hash(conn, long) == %{"A x" => "60", "A y" => "41"}
    assert hash(conn, short) == %{}
    assert hash(conn, key(suite, "durations")) == %{"long" => "0", "short" => "0"}
  end

  test "a piece of a file writes only the durations of its tests", context do
    %{conn: conn, suite: suite, run_key: run_key} = context
    tests = key(suite, "tests:long")
    failed = key(suite, "branch:main:failed")
    known = ["A x", "1000", "A gone", "5", "A elsewhere", "7"]
    Redix.command!(conn, ["HSET", tests | known])
    Redix.command!(conn, ["SADD", failed, "long"])
    split = %{ms: 100, pieces: %{"long" => ["A x", "A gone"]}}

    # A failed piece changes nothing.
    tracker = run_share(context, split, %{"long" => A}, fn A -> [x: 1_000] end, true)
    assert Tracker.finish(tracker) == :ok
    assert hash(conn, key(run_key, "done")) == %{"s1" => "failed"}
    assert hash(conn, tests) == %{"A x" => "1000", "A gone" => "5", "A elsewhere" => "7"}

    # The lane is run again.
    tracker = run_share(context, split, %{"long" => A}, fn A -> [x: 1_000, new: 2_000] end)
    assert Tracker.finish(tracker) == :ok
    assert Tracker.confirm_share(tracker) == :ok
    assert hash(conn, key(run_key, "done")) == %{"s1" => "passed"}
    assert hash(conn, tests) == %{"A x" => "1", "A new" => "2", "A elsewhere" => "7"}

    assert hash(conn, key(suite, "durations")) == %{}
    assert hash(conn, key(suite, "kinds")) == %{"long" => "sync"}
    assert set(conn, failed) == ["long"]
  end

  test "names the batches that never finished", %{tracker: tracker} do
    load(tracker, 0, "a", A)
    Tracker.module_started(tracker, A, 0)
    assert Tracker.finish(tracker) == {:error, {:unfinished, [{:batch, 0}]}}
  end

  test "a share that passed stays failed when a batch never finished", context do
    %{tracker: tracker, conn: conn, run_key: run_key} = context
    Tracker.loaded(tracker, {:share, 1}, [])
    load(tracker, 0, "a", A)
    Tracker.module_started(tracker, A, 0)

    error = {:error, {:unfinished, [{:batch, 0}]}}
    assert Tracker.finish(tracker) == error
    assert Tracker.confirm_share(tracker) == error
    assert hash(conn, key(run_key, "done")) == %{"s1" => "failed"}
  end

  test "reports a lost store to a lane waiting for demand", context do
    %{tracker: tracker, store: store} = context
    load(tracker, 0, "a", A)
    load(tracker, 1, "b", B)
    demand = Task.async(fn -> await_started(tracker) end)
    assert Task.yield(demand, 50) == nil

    Redix.stop(store)
    # Module A finishes without its start having been seen, so demand stays low.
    Tracker.module_finished(tracker, A, 0, false)
    assert {:error, %Redix.ConnectionError{}} = Task.await(demand)
    assert {:error, %Redix.ConnectionError{}} = Tracker.finish(tracker)
  end

  # Does not look for an idle core, which depends on what else runs.
  defp await_started(tracker), do: Tracker.await_demand(tracker, 0)

  defp spin, do: spin()

  # As the lane reports a file with one async module.
  defp load(tracker, batch, path, module) do
    Tracker.registered(tracker, module, 1, true)
    Tracker.loaded(tracker, {:batch, batch}, [{path, %{module => :async}}])
  end

  # A lane whose share has sync files with one module each, all of which have run.
  defp run_share(%{store: store, config: config}, split, files, times, failed? \\ false) do
    {:ok, tracker} = Tracker.start_link(store, config, split)

    Tracker.loaded(
      tracker,
      {:share, 1},
      for({path, module} <- files, do: {path, %{module => :sync}})
    )

    for {_path, module} <- files do
      Tracker.registered(tracker, module, 1, false)
      Tracker.module_started(tracker, module, 0)
      Tracker.module_finished(tracker, module, 0, failed?, times.(module))
    end

    tracker
  end

  defp finish_module(tracker, module) do
    Tracker.module_started(tracker, module, 0)
    Tracker.module_finished(tracker, module, 0, false)
  end
end
