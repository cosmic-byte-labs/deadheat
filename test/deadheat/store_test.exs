defmodule Deadheat.StoreTest do
  use ExUnit.Case, async: true

  import Deadheat.Test.Seed, only: [setup_suite: 1, hash: 2, set: 2, key: 2]

  alias Deadheat.Store
  alias Deadheat.Test.Seed

  @moduletag :redis

  setup :setup_suite

  @two_batches [
    batches: [["test/a_test.exs"], ["test/b_test.exs", "test/c_test.exs"]],
    shares: [["test/s_test.exs"], []]
  ]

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
                files_sha256: "211374bfc02b4c2c82417389b99960509ba56e2d68b27dc52fb1304e6f3a95b9"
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

  test "reads the share of a lane", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, @two_batches)
    assert Store.fetch_share(conn, run_key, 1) == {:ok, ["test/s_test.exs"]}
    assert Store.fetch_share(conn, run_key, 2) == {:ok, []}
    assert Store.fetch_share(conn, run_key, 3) == {:error, :share_not_found}
  end

  test "hands out each batch once, in order", %{conn: conn, run_key: run_key} do
    Seed.run(conn, run_key, @two_batches)
    assert Store.claim(conn, run_key, 2, 2) == {:ok, {:batch, 0, ["test/a_test.exs"]}}

    assert Store.claim(conn, run_key, 1, 2) ==
             {:ok, {:batch, 1, ["test/b_test.exs", "test/c_test.exs"]}}

    assert Store.claim(conn, run_key, 1, 2) == {:ok, :finished}
    assert Store.claim(conn, run_key, 2, 2) == {:ok, :finished}

    assert hash(conn, key(run_key, "holders")) == %{"0" => "2", "1" => "1"}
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

    assert hash(conn, key(run_key, "holders")) == %{"0" => "1"}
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
    assert :ok = Store.record_durations(conn, suite, :trusted, [{"a", 400}, {"b", 20}])
    assert :ok = Store.record_durations(conn, suite, :trusted, [])

    assert hash(conn, key(suite, "durations")) == %{"a" => "800", "b" => "13"}
    assert Redix.command!(conn, ["TTL", key(suite, "durations")]) == -1
  end

  test "a branch keeps its own durations for 14 days", %{conn: conn, suite: suite} do
    assert :ok = Store.record_durations(conn, suite, {:branch, "topic/x"}, [{"a", 5}])
    assert hash(conn, key(suite, "branch:topic/x:durations")) == %{"a" => "5"}
    assert hash(conn, key(suite, "durations")) == %{}
    assert_ttl(conn, key(suite, "branch:topic/x:durations"), 1_209_600)
  end

  test "records kinds", %{conn: conn, suite: suite} do
    assert :ok = Store.record_kinds(conn, suite, [{"a", :async}, {"b", :sync}])
    assert :ok = Store.record_kinds(conn, suite, [{"b", :grouped}])
    assert :ok = Store.record_kinds(conn, suite, [])
    assert hash(conn, key(suite, "kinds")) == %{"a" => "async", "b" => "grouped"}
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

    for expected <- [
          {:batch, 0, ["test/a_test.exs"]},
          {:batch, 1, ["test/b_test.exs", "test/c_test.exs"]},
          :finished
        ] do
      id = Redix.command!(store, ["CLIENT", "ID"])
      assert Redix.command!(conn, ["CLIENT", "KILL", "ID", id]) == 1
      # Lets Redix notice, so that the claim is refused and not lost.
      Process.sleep(20)
      assert Store.claim(store, run_key, 1, 2) == {:ok, expected}
    end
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
