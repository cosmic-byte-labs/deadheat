defmodule Deadheat.StoreTest do
  use ExUnit.Case, async: true

  import Deadheat.Test.Seed, only: [setup_suite: 1, hash: 2, holders: 2, set: 2, key: 2]

  alias Deadheat.Store
  alias Deadheat.Test.FakeStore
  alias Deadheat.Test.Seed

  @moduletag :redis

  setup :setup_suite

  @two_batches [
    batches: [["test/a_test.exs"], ["test/b_test.exs", "test/c_test.exs"]],
    shares: [["test/s_test.exs"], []]
  ]
  @batch_0 {:batch, 0, %{files: ["test/a_test.exs"], predicted_ms: 1000}}
  @batch_1 {:batch, 1, %{files: ["test/b_test.exs", "test/c_test.exs"], predicted_ms: 1000}}

  describe "connect/1" do
    test "answers a usable connection" do
      assert {:ok, store} = Store.connect(Seed.url())
      assert {:error, :run_not_found} = Store.fetch_meta(store, "none:none:1")
    end

    test "fails when the server refuses the login" do
      url = Seed.url() |> URI.parse() |> Map.put(:userinfo, "nobody:wrong") |> URI.to_string()
      assert {:error, {:no_connection, _, _} = reason} = Store.connect(url)
      assert Store.format_error(reason) =~ "refused the connection: WRONGPASS"
    end
  end

  test "reads the description of a run", %{conn: conn, run_key: run_key, suite: suite} do
    Seed.run(conn, run_key, [branch: "topic"] ++ @two_batches)

    assert Store.fetch_meta(conn, run_key) ==
             {:ok,
              %{
                suite: suite,
                branch: "topic",
                lanes: 2,
                batches: 2,
                files: 4,
                files_sha256: "211374bfc02b4c2c82417389b99960509ba56e2d68b27dc52fb1304e6f3a95b9",
                split_ms: 30_000
              }}
  end

  test "refuses a run that does not identify its files", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, [without: ["files_sha256"]] ++ @two_batches)
    assert {:error, :files_unknown} = Store.fetch_meta(conn, run_key)
    assert Store.format_error(:files_unknown) =~ "written by an older deadheat start"
  end

  test "refuses another layout", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, [layout: "2"] ++ @two_batches)
    assert {:error, {:unsupported_layout, "2"} = reason} = Store.fetch_meta(conn, run_key)
    assert Store.format_error(reason) =~ "update deadheat"
  end

  test "reads all shares and all batches", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, [batches_ms: [900, 800], shares_ms: [70, 0]] ++ @two_batches)

    assert Store.fetch_shares(conn, run_key, 2) ==
             {:ok,
              [
                %{files: ["test/s_test.exs"], pieces: [], predicted_ms: 70},
                %{files: [], pieces: [], predicted_ms: 0}
              ]}

    assert Store.fetch_shares(conn, run_key, 3) == {:error, :share_not_found}

    assert Store.fetch_plan(conn, run_key) ==
             {:ok,
              [
                %{files: ["test/a_test.exs"], predicted_ms: 900},
                %{files: ["test/b_test.exs", "test/c_test.exs"], predicted_ms: 800}
              ]}

    Redix.command!(conn, ["RPUSH", key(run_key, "plan"), "{}"])
    assert Store.fetch_plan(conn, run_key) == {:error, {:malformed, "batch"}}
  end

  test "reads the pieces of split files", %{conn: conn, run_key: run_key} do
    long = "test/long_test.exs"
    shares = [["a", {long, ["M test a"], true}], [{long, ["M test b"], false}]]
    Seed.run(conn, run_key, batches: [], shares: shares)

    assert Store.fetch_shares(conn, run_key, 2) ==
             {:ok,
              [
                %{
                  files: ["a"],
                  pieces: [%{file: long, tests: ["M test a"], owner?: true}],
                  predicted_ms: 1000
                },
                %{
                  files: [],
                  pieces: [%{file: long, tests: ["M test b"], owner?: false}],
                  predicted_ms: 1000
                }
              ]}

    broken = ~s({"files":[],"pieces":[{"file":"a"}],"predicted_ms":1})
    Redix.command!(conn, ["HSET", key(run_key, "shares"), "1", broken])
    assert Store.fetch_shares(conn, run_key, 2) == {:error, {:malformed, "fixed share"}}
  end

  test "a lane that stops at a limit leaves the rest to be claimed", context do
    %{conn: conn, run_key: run_key} = context
    Seed.run(conn, run_key, @two_batches)
    assert Store.claim(conn, run_key, 1, 0) == {:ok, :finished}
    assert Store.claim(conn, run_key, 1, 1) == {:ok, @batch_0}
    assert Store.claim(conn, run_key, 1, 1) == {:ok, :finished}
    assert Store.claim(conn, run_key, 2, 2) == {:ok, @batch_1}
  end

  test "hands out each batch once, in order", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, @two_batches)
    assert Store.claim(conn, run_key, 2, 2) == {:ok, @batch_0}
    assert Store.claim(conn, run_key, 1, 2) == {:ok, @batch_1}
    assert Store.claim(conn, run_key, 1, 2) == {:ok, :finished}
    assert Store.claim(conn, run_key, 2, 2) == {:ok, :finished}

    assert holders(conn, run_key) == %{"0" => "2", "1" => "1"}
    assert_ttl(conn, key(run_key, "holders"), 604_800)
  end

  test "a lost counter or batch is not taken for a finished run", context do
    %{conn: conn, run_key: run_key} = context
    Seed.run(conn, run_key, @two_batches)
    {:ok, {:batch, 0, _}} = Store.claim(conn, run_key, 1, 2)

    Redix.command!(conn, ["DEL", key(run_key, "plan")])
    assert Store.claim(conn, run_key, 1, 2) == {:error, :run_lost}

    Seed.run(conn, run_key, @two_batches)
    Redix.command!(conn, ["DEL", key(run_key, "next")])
    assert Store.claim(conn, run_key, 1, 2) == {:error, :run_lost}

    assert holders(conn, run_key) == %{"0" => "1"}
    assert Store.format_error(:run_lost) =~ "lost part of the run"
  end

  test "only the holder marks a batch done, and passed is final", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, @two_batches)
    {:ok, {:batch, 0, _}} = Store.claim(conn, run_key, 1, 2)

    assert Store.done(conn, run_key, {:batch, 0}, 2, :passed) == {:ok, :refused}
    assert Store.done(conn, run_key, {:batch, 1}, 1, :passed) == {:ok, :refused}
    assert Store.done(conn, run_key, {:share, 1}, 2, :passed) == {:ok, :refused}

    assert Store.done(conn, run_key, {:batch, 0}, 1, :failed) == {:ok, :applied}
    assert Store.done(conn, run_key, {:batch, 0}, 1, :passed) == {:ok, :applied}
    assert Store.done(conn, run_key, {:batch, 0}, 1, :failed) == {:ok, :refused}
    assert Store.done(conn, run_key, {:share, 2}, 2, :failed) == {:ok, :applied}

    assert hash(conn, key(run_key, "done")) == %{"b0" => "passed", "s2" => "failed"}
    assert_ttl(conn, key(run_key, "done"), 604_800)
  end

  test "durations move a third of the way", %{conn: conn, suite: suite} do
    assert :ok = Store.record_durations(conn, suite, :trusted, [{"a", 1000}, {"b", 10}])
    assert :ok = Store.record_durations(conn, suite, :trusted, [{"a", 700}, {"b", 13}])
    assert :ok = Store.record_durations(conn, suite, :trusted, [])

    assert hash(conn, key(suite, "durations")) == %{"a" => "900", "b" => "11"}
    assert Redix.command!(conn, ["TTL", key(suite, "durations")]) == -1
  end

  test "a duration below half or above double replaces the stored one", context do
    %{conn: conn, suite: suite} = context

    # Path, stored, measured, stored after that.
    cases = [
      {"fixed", 278_000, 8_000, 8_000},
      {"slower", 8_000, 278_000, 278_000},
      {"half", 1_000, 500, 833},
      {"below half", 1_000, 499, 499},
      {"below half of an odd number", 1_001, 500, 500},
      {"double", 1_000, 2_000, 1_333},
      {"above double", 1_000, 2_001, 2_001},
      {"from zero", 0, 5, 5},
      {"to zero", 5, 0, 0},
      {"still zero", 0, 0, 0}
    ]

    stored = for {path, ms, _, _} <- cases, do: {path, ms}
    measured = for {path, _, ms, _} <- cases, do: {path, ms}
    expected = Map.new(cases, fn {path, _, _, ms} -> {path, to_string(ms)} end)

    for {scope, name} <- [
          {:trusted, "durations"},
          {{:branch, "topic"}, "branch:topic:durations"}
        ] do
      assert :ok = Store.record_durations(conn, suite, scope, stored)
      assert :ok = Store.record_durations(conn, suite, scope, measured)
      assert hash(conn, key(suite, name)) == expected
    end
  end

  test "an outlier is gone after the next ordinary run", %{conn: conn, suite: suite} do
    for {measured, stored} <- [{1_000, "1000"}, {9_000, "9000"}, {1_100, "1100"}] do
      assert :ok = Store.record_durations(conn, suite, :trusted, [{"a", measured}])
      assert hash(conn, key(suite, "durations")) == %{"a" => stored}
    end
  end

  # As when the answer was lost and the command is sent again.
  test "a measurement recorded twice is approached or kept, never passed", context do
    %{conn: conn, suite: suite} = context
    stored = [{"faster", 1_000}, {"slower", 1_000}, {"fixed", 278_000}, {"broken", 8_000}]
    measured = [{"faster", 500}, {"slower", 2_000}, {"fixed", 8_000}, {"broken", 278_000}]
    assert :ok = Store.record_durations(conn, suite, :trusted, stored)
    assert :ok = Store.record_durations(conn, suite, :trusted, measured)
    assert :ok = Store.record_durations(conn, suite, :trusted, measured)

    assert hash(conn, key(suite, "durations")) ==
             %{"faster" => "722", "slower" => "1555", "fixed" => "8000", "broken" => "278000"}
  end

  test "a branch keeps its own durations for 14 days", %{conn: conn, suite: suite} do
    assert :ok = Store.record_durations(conn, suite, {:branch, "topic/x"}, [{"a", 5}])
    assert hash(conn, key(suite, "branch:topic/x:durations")) == %{"a" => "5"}
    assert hash(conn, key(suite, "durations")) == %{}
    assert_ttl(conn, key(suite, "branch:topic/x:durations"), 1_209_600)
  end

  test "keeps the durations of the tests that a file still has", context do
    %{conn: conn, suite: suite} = context
    of_suite = key(suite, "tests:a")
    of_branch = key(suite, "branch:topic:tests:a")

    assert Store.record_tests(conn, suite, :trusted, "a", [{"M x", 900}, {"M y", 9}], :all) == :ok
    assert Store.record_tests(conn, suite, :trusted, "a", [{"M x", 600}, {"M z", 1}], :all) == :ok
    assert hash(conn, of_suite) == %{"M x" => "800", "M z" => "1"}
    assert Redix.command!(conn, ["TTL", of_suite]) == -1

    # Of a piece, only the planned tests that did not run are gone.
    assert Store.record_tests(conn, suite, :trusted, "a", [{"M new", 5}], ["M z"]) == :ok
    assert hash(conn, of_suite) == %{"M x" => "800", "M new" => "5"}

    assert Store.record_tests(conn, suite, {:branch, "topic"}, "a", [{"M x", 7}], ["M x"]) == :ok
    assert hash(conn, of_branch) == %{"M x" => "7"}
    assert_ttl(conn, of_branch, 14 * 24 * 60 * 60)

    assert Store.forget_tests(conn, suite, {:branch, "topic"}, ["a", "b"]) == :ok
    assert hash(conn, of_branch) == %{}
    assert hash(conn, of_suite) != %{}
  end

  test "records kinds", %{conn: conn, suite: suite} do
    assert :ok = Store.record_kinds(conn, suite, [{"a", :async}, {"b", :sync}])
    assert :ok = Store.record_kinds(conn, suite, [{"b", :grouped}])
    assert :ok = Store.record_kinds(conn, suite, [])
    assert hash(conn, key(suite, "kinds")) == %{"a" => "async", "b" => "grouped"}
  end

  test "the times of a run's lanes become the suite's when all are there", context do
    %{conn: conn, suite: suite, run_key: run_key} = context
    times = fn -> Redix.command!(conn, ["GET", key(suite, "lane_ms")]) end
    sorted = fn -> times.() |> JSON.decode!() |> Enum.sort() end

    # Of an earlier run with more lanes.
    for lane <- 1..4, do: assert(:ok = record_time(conn, suite, "#{suite}:run:0", lane, 4, lane))
    assert sorted.() == [1, 2, 3, 4]

    assert :ok = record_time(conn, suite, run_key, 2, 2, 700)
    assert_ttl(conn, key(run_key, "lane_ms"), 604_800)
    # As when the lane is run again.
    assert :ok = record_time(conn, suite, run_key, 2, 2, 800)
    assert sorted.() == [1, 2, 3, 4]

    assert :ok = record_time(conn, suite, run_key, 1, 2, 900)
    assert sorted.() == [800, 900]
    assert Redix.command!(conn, ["TTL", key(suite, "lane_ms")]) == -1
  end

  test "tells which of a lane's batches have not passed", %{conn: conn, run_key: run_key} do
    # More than ten, so that the order of the numbers is not that of their digits.
    Seed.run(conn, run_key, batches: for(n <- 0..11, do: ["#{n}"]), shares: [[], []])
    fresh = %{held: [], replay: [], share_passed?: false, again?: false}
    assert Store.fetch_lane_state(conn, run_key, 1) == {:ok, fresh}

    # The claims of lane 2 keep the numbers 0 to 11, which are batches and not lanes.
    for _ <- 0..11, do: {:ok, {:batch, _, _}} = Store.claim(conn, run_key, 2, 12)
    assert Store.fetch_lane_state(conn, run_key, 1) == {:ok, fresh}

    for index <- 0..11, index not in [2, 5, 10] do
      assert Store.done(conn, run_key, {:batch, index}, 2, :passed) == {:ok, :applied}
    end

    # Batches 2 and 10 have no marker.
    assert Store.done(conn, run_key, {:batch, 5}, 2, :failed) == {:ok, :applied}

    assert Store.fetch_lane_state(conn, run_key, 2) ==
             {:ok,
              %{
                held: Enum.to_list(0..11),
                replay: [2, 5, 10],
                share_passed?: false,
                again?: true
              }}
  end

  test "tells whether a lane's share has passed", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, @two_batches)
    state = %{held: [], replay: [], share_passed?: false, again?: true}

    assert Store.done(conn, run_key, {:share, 1}, 1, :failed) == {:ok, :applied}
    assert Store.fetch_lane_state(conn, run_key, 1) == {:ok, state}
    assert Store.fetch_lane_state(conn, run_key, 2) == {:ok, %{state | again?: false}}

    assert Store.done(conn, run_key, {:share, 1}, 1, :passed) == {:ok, :applied}
    assert Store.fetch_lane_state(conn, run_key, 1) == {:ok, %{state | share_passed?: true}}
  end

  test "updates the failed set of a branch", %{conn: conn, suite: suite} do
    failed = key(suite, "branch:topic:failed")
    assert :ok = Store.update_failed(conn, suite, "topic", failed: ["a", "b"], passed: ["c"])
    assert :ok = Store.update_failed(conn, suite, "topic", failed: ["c"], passed: ["a"])
    assert :ok = Store.update_failed(conn, suite, "topic", failed: [], passed: [])
    assert set(conn, failed) == ["b", "c"]
    assert_ttl(conn, failed, 1_209_600)
  end

  test "an error inside a pipeline is an error", %{conn: conn, suite: suite} do
    Redix.command!(conn, ["SET", key(suite, "branch:topic:failed"), "a string"])

    assert {:error, %Redix.Error{}} =
             Store.update_failed(conn, suite, "topic", failed: ["a"], passed: [])
  end

  test "a connection that is dropped is made again", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, @two_batches)
    {:ok, store} = Store.connect(Seed.url())

    for expected <- [@batch_0, @batch_1, :finished] do
      id = Redix.command!(store, ["CLIENT", "ID"])
      assert Redix.command!(conn, ["CLIENT", "KILL", "ID", id]) == 1
      # Lets Redix notice, so that the claim is refused and not lost.
      Process.sleep(20)
      assert Store.claim(store, run_key, 1, 2) == {:ok, expected}
    end
  end

  test "a claim whose answer was lost gets the same batch again", context do
    %{conn: conn, run_key: run_key} = context
    Seed.run(conn, run_key, @two_batches)

    # Passes requests on to the store, which runs them also when the answer is lost.
    url = URI.parse(Seed.url())
    {:ok, redis} = :gen_tcp.connect(to_charlist(url.host), url.port, [:binary, active: false])

    pass = fn request ->
      :ok = :gen_tcp.send(redis, request)
      {:ok, answer} = :gen_tcp.recv(redis, 0)
      answer
    end

    lose = fn request ->
      pass.(request)
      :close
    end

    # Selects the database and says PING, and later only selects the database.
    port =
      FakeStore.start([
        [pass, pass, lose],
        [pass, lose],
        [pass, pass, pass, lose],
        [pass, pass, pass]
      ])

    {:ok, store} = FakeStore.connect(URI.to_string(%{url | host: "127.0.0.1", port: port}))
    assert Store.claim(store, run_key, 1, 2) == {:ok, @batch_0}
    # The last batch, so its claim is sent again when none is left.
    assert Store.claim(store, run_key, 1, 2) == {:ok, @batch_1}
    assert Store.claim(store, run_key, 1, 2) == {:ok, :finished}

    assert holders(conn, run_key) == %{"0" => "1", "1" => "1"}
    assert Redix.command!(conn, ["GET", key(run_key, "next")]) == "2"
  end

  test "a lane that is run again finds the batches it held, but not by claiming", context do
    %{conn: conn, run_key: run_key} = context
    Seed.run(conn, run_key, @two_batches)
    assert Store.claim(conn, run_key, 1, 2) == {:ok, @batch_0}

    {:ok, again} = Store.connect(Seed.url())
    assert {:ok, %{replay: [0]}} = Store.fetch_lane_state(again, run_key, 1)
    assert Store.claim(again, run_key, 1, 2) == {:ok, @batch_1}
    assert Store.claim(again, run_key, 1, 2) == {:ok, :finished}
  end

  defp record_time(conn, suite, run_key, lane, lanes, ms),
    do: Store.record_lane_time(conn, suite, run_key, lane, lanes, ms)

  # Called in the process that sends the commands, also for other tests.
  def report_sent(_event, _numbers, %{commands: commands}, owner) do
    if self() == owner, do: send(owner, {:sent, commands})
  end

  test "history is written 500 files at a time", %{conn: conn, suite: suite} do
    id = {__MODULE__, suite}
    :telemetry.attach(id, [:redix, :pipeline, :start], &__MODULE__.report_sent/4, self())
    paths = for number <- 1..1001, do: "test/#{number}_test.exs"

    :ok = Store.record_durations(conn, suite, :trusted, for(path <- paths, do: {path, 7}))
    assert_received {:sent, evals}
    # The command, the script, the number of keys, the key and the lifetime.
    assert Enum.map(evals, &(length(&1) - 5)) == [1000, 1000, 2]

    :ok = Store.record_kinds(conn, suite, for(path <- paths, do: {path, :async}))
    assert_received {:sent, sets}
    assert Enum.map(sets, &(length(&1) - 2)) == [1000, 1000, 2]

    :ok = Store.update_failed(conn, suite, "topic", failed: paths, passed: [])
    :ok = Store.update_failed(conn, suite, "topic", failed: [], passed: tl(paths))
    assert_received {:sent, [["SADD" | _], ["SADD" | _], ["SADD", _, _], ["EXPIRE" | _]]}
    assert_received {:sent, [["SREM" | _], ["SREM" | _], ["EXPIRE" | _]]}
    :telemetry.detach(id)

    assert hash(conn, key(suite, "durations")) == Map.new(paths, &{&1, "7"})
    assert map_size(hash(conn, key(suite, "kinds"))) == 1001
    assert set(conn, key(suite, "branch:topic:failed")) == ["test/1_test.exs"]
  end

  test "a connection that is gone for good is an error, not an exit", %{run_key: run_key} do
    {:ok, store} = Store.connect(Seed.url())
    Redix.stop(store)
    assert {:error, %Redix.ConnectionError{} = error} = Store.claim(store, run_key, 1, 2)
    assert Store.format_error(error) =~ "the connection to the store was lost"
  end

  defp assert_ttl(conn, key, expected) do
    assert Redix.command!(conn, ["TTL", key]) in (expected - 5)..expected
  end
end
