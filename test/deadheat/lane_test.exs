defmodule Deadheat.LaneTest do
  # The failures a pulling lane reports before it touches ExUnit.
  use ExUnit.Case, async: true

  import Deadheat.Test.Seed, only: [setup_suite: 1, hash: 2, key: 2]
  import ExUnit.CaptureLog

  alias Deadheat.Config
  alias Deadheat.Lane
  alias Deadheat.Test.Seed

  @moduletag :redis

  setup :setup_suite

  setup %{suite: suite, run_key: run_key} do
    %{
      config: %Config{
        mode: :pull,
        lane: 1,
        lanes: 1,
        run_key: run_key,
        redis_url: Seed.url(),
        suite: suite,
        branch: "main"
      }
    }
  end

  test "the run does not exist", %{config: config} do
    assert {:error, message} = Lane.run_pull(config, ["a"])
    assert message =~ "expired or was never started"
  end

  test "the layout is another one", %{config: config, conn: conn} do
    Seed.run(conn, config.run_key, layout: "1", batches: [["a"]], shares: [[]])
    assert {:error, message} = Lane.run_pull(config, ["a"])
    assert message =~ "update deadheat"
  end

  test "the run was started with other settings", %{config: config, conn: conn} do
    Seed.run(conn, config.run_key, batches: [["a"]], shares: [[]])

    for {field, value} <- [lanes: 2, suite: "other", branch: "other"] do
      assert {:error, message} = Lane.run_pull(Map.put(config, field, value), ["a"])
      assert message =~ "started with #{field}"
    end
  end

  test "the run was started with other files", %{config: config, conn: conn} do
    Seed.run(conn, config.run_key, batches: [["a"], ["b"]], shares: [["c"]])

    for files <- [["a", "b"], ["a", "b", "c", "d"], ["a", "b", "x"]] do
      assert {:error, message} = Lane.run_pull(config, files)
      assert message =~ "3 planned, #{length(files)} found"
      assert message =~ "the same patterns or file list"
    end

    assert Redix.command!(conn, ["GET", key(config.run_key, "next")]) == "0"
    assert hash(conn, key(config.run_key, "holders")) == %{}
  end

  test "the run does not identify its files", %{config: config, conn: conn} do
    Seed.run(conn, config.run_key, without: ["files_sha256"], batches: [["a"]], shares: [[]])
    assert {:error, message} = Lane.run_pull(config, ["a"])
    assert message =~ "written by an older deadheat start"
    assert Redix.command!(conn, ["GET", key(config.run_key, "next")]) == "0"
  end

  test "the store cannot be reached", %{config: config} do
    assert {:error, message} = Lane.run_pull(%{config | redis_url: "redis://127.0.0.1:1"}, ["a"])
    assert message == "cannot connect to the store at 127.0.0.1:1: connection refused"
  end

  test "the store refuses the login", %{config: config} do
    url = Seed.url() |> URI.parse() |> Map.put(:userinfo, "nobody:pa55word")
    %{host: host, port: port} = url

    log =
      capture_log(fn ->
        assert {:error, message} = Lane.run_pull(%{config | redis_url: URI.to_string(url)}, ["a"])
        assert message =~ "the store at #{host}:#{port} refused the connection: WRONGPASS"
        refute message =~ ~r/nobody|pa55word/
      end)

    refute log =~ ~r/nobody|pa55word/
  end
end
