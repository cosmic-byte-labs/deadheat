defmodule Deadheat.Store.ConnectionTest do
  # Captures the log, and what other tests log would end up in it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Deadheat.Store
  alias Deadheat.Test.FakeStore

  @ok "+OK\r\n"
  @pong "+PONG\r\n"
  @refused "-WRONGPASS invalid username-password pair or user is disabled.\r\n"

  test "says which store cannot be reached" do
    assert {:error, reason} = Store.connect("redis://someone:secret@127.0.0.1:1")

    assert Store.format_error(reason) ==
             "cannot connect to the store at 127.0.0.1:1: connection refused"
  end

  test "says what is wrong with the URL" do
    assert {:error, reason} = Store.connect("http://127.0.0.1")
    assert Store.format_error(reason) =~ "must start with redis://"
  end

  test "sends the user name and password of the URL" do
    port = FakeStore.start([[@ok, @pong, @ok]])
    assert {:ok, store} = Store.connect("redis://someone:secret@127.0.0.1:#{port}")
    assert :ok = Store.record_kinds(store, "s", [{"a", :async}])
  end

  test "a login refused at the start stays out of the log" do
    port = FakeStore.start([[@refused]])

    log =
      capture_log(fn ->
        assert {:error, reason} = Store.connect("redis://someone:secret@127.0.0.1:#{port}")

        assert Store.format_error(reason) =~
                 "the store at 127.0.0.1:#{port} refused the connection: WRONGPASS"
      end)

    assert_clean(log)
  end

  test "a login refused when connecting again stays out of the log" do
    port = FakeStore.start([[@ok, @pong, :close], [@refused]])

    log =
      capture_log(fn ->
        {:ok, store} = Store.connect("redis://someone:secret@127.0.0.1:#{port}")
        assert {:error, _} = Store.fetch_meta(store, "s:1:1")
      end)

    assert_clean(log)
  end

  test "an answer that is not Redis's stays out of the log" do
    port = FakeStore.start([[@ok, @pong, "HTTP/1.1 400 Bad Request\r\n"]])

    log =
      capture_log(fn ->
        {:ok, store} = Store.connect("redis://someone:secret@127.0.0.1:#{port}")
        assert {:error, _} = Store.fetch_meta(store, "s:1:1")
      end)

    assert_clean(log)
  end

  test "a server that is no Redis at all is named" do
    port = FakeStore.start([["HTTP/1.1 400 Bad Request\r\n"]])

    log =
      capture_log(fn ->
        assert {:error, reason} = Store.connect("redis://someone:secret@127.0.0.1:#{port}")

        assert Store.format_error(reason) ==
                 "what listens at 127.0.0.1:#{port} does not answer like a Redis server"
      end)

    assert_clean(log)
  end

  test "crash reports of other Redix connections are still logged" do
    port = FakeStore.start([[@ok, @pong], [@refused]])
    {:ok, _store} = Store.connect("redis://someone:secret@127.0.0.1:#{port}")

    log =
      capture_log(fn ->
        task =
          Task.async(fn ->
            Process.flag(:trap_exit, true)
            {:ok, conn} = Redix.start_link(port: port, password: "x")
            assert_receive {:EXIT, ^conn, _}
          end)

        Task.await(task)
      end)

    assert log =~ "Redix.Connection"
  end

  test "a claim whose answer was lost is sent again and takes the next batch" do
    batch = ~s({"files":["b"]})
    reply = "*3\r\n$5\r\nbatch\r\n$1\r\n1\r\n$#{byte_size(batch)}\r\n#{batch}\r\n"
    port = FakeStore.start([[@pong, :close], [reply]])

    {:ok, store} = Store.connect("redis://127.0.0.1:#{port}")
    assert Store.claim(store, "s:1:1", 1, 2) == {:ok, {:batch, 1, ["b"]}}
  end

  # Redix's own line, "Disconnected from Redis due to error", may be there.
  defp assert_clean(log), do: refute(log =~ ~r/secret|someone|State:|Redix\./)
end
