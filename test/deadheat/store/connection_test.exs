defmodule Deadheat.Store.ConnectionTest do
  # Captures the log, and what other tests log would end up in it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Deadheat.Store
  alias Deadheat.Test.FakeStore

  @ok "+OK\r\n"
  @pong "+PONG\r\n"
  @refused "-WRONGPASS invalid username-password pair or user is disabled.\r\n"

  @ipv6 {0, 0, 0, 0, 0, 0, 0, 1}
  @no_ipv6 :inet.getaddr(~c"localhost", :inet6) != {:ok, @ipv6} or
             match?({:error, _}, :gen_tcp.listen(0, ip: @ipv6))

  test "says which store cannot be reached" do
    assert {:error, reason} = Store.connect("redis://someone:secret@127.0.0.1:1")

    assert Store.format_error(reason) ==
             "cannot connect to the store at 127.0.0.1:1: connection refused"
  end

  test "says why a name cannot be reached" do
    assert {:error, reason} = Store.connect("redis://localhost:1")

    assert Store.format_error(reason) ==
             "cannot connect to the store at localhost:1: connection refused"
  end

  for host <- ["localhost", "[::1]"] do
    @tag skip: @no_ipv6
    test "finds a store that listens on IPv6 only at #{host}" do
      port = FakeStore.start([[@ok, @pong, @ok]], @ipv6)
      assert {:ok, store} = FakeStore.connect("redis://someone:secret@#{unquote(host)}:#{port}")
      assert :ok = Store.record_kinds(store, "s", [{"a", :async}])
    end
  end

  @tag skip: @no_ipv6
  test "a login refused over IPv6 is reported and stays out of the log" do
    port = FakeStore.start([[@refused]], @ipv6)

    log =
      capture_log(fn ->
        assert {:error, reason} = Store.connect("redis://someone:secret@localhost:#{port}")

        assert Store.format_error(reason) =~
                 "the store at localhost:#{port} refused the connection: WRONGPASS"
      end)

    assert_clean(log)
  end

  test "says what is wrong with the URL" do
    assert {:error, reason} = Store.connect("http://127.0.0.1")
    assert Store.format_error(reason) =~ "must start with redis://"
  end

  test "sends the user name and password of the URL" do
    port = FakeStore.start([[@ok, @pong, @ok]])
    assert {:ok, store} = FakeStore.connect("redis://someone:secret@127.0.0.1:#{port}")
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
        {:ok, store} = FakeStore.connect("redis://someone:secret@127.0.0.1:#{port}")
        assert {:error, _} = Store.fetch_meta(store, "s:1:1")
      end)

    assert_clean(log)
  end

  test "an answer that is not Redis's stays out of the log" do
    port = FakeStore.start([[@ok, @pong, "HTTP/1.1 400 Bad Request\r\n"]])

    log =
      capture_log(fn ->
        {:ok, store} = FakeStore.connect("redis://someone:secret@127.0.0.1:#{port}")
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
    {:ok, store} = Store.connect("redis://someone:secret@127.0.0.1:#{port}")
    # Or it connects again and gets the refusal.
    Process.exit(store, :kill)

    log =
      capture_log(fn ->
        task =
          Task.async(fn ->
            Process.flag(:trap_exit, true)
            {:ok, conn} = Redix.start_link(port: port, password: "x")
            # The default of 100 ms is too short on a busy machine.
            assert_receive {:EXIT, ^conn, _}, 4_000
          end)

        Task.await(task)
      end)

    assert log =~ "Redix.Connection"
  end

  # Redix's own line, "Disconnected from Redis due to error", may be there.
  defp assert_clean(log), do: refute(log =~ ~r/secret|someone|State:|Redix\./)
end
