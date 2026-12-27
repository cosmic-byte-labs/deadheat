defmodule Deadheat.Store.TLSTest do
  # Changes which certificates the VM trusts, and captures the log.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Deadheat.Store
  alias Deadheat.Test.FakeStore
  alias Deadheat.Test.TLS

  @ok "+OK\r\n"
  @pong "+PONG\r\n"

  @untrusted "its certificate is not signed by an authority that this machine trusts"
  @other_name "its certificate is not valid for this host name"

  @ipv6 {0, 0, 0, 0, 0, 0, 0, 1}
  @no_ipv6 :inet.getaddr(~c"localhost", :inet6) != {:ok, @ipv6} or
             match?({:error, _}, :gen_tcp.listen(0, ip: @ipv6))

  describe "with a certificate for one name" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      [right, wrong] = TLS.certificates(dir, ["localhost", "elsewhere.test"])
      %{right: right, wrong: wrong}
    end

    test "sends the login, and the name that it wants to reach", %{right: right} do
      test = self()

      names = fn name ->
        send(test, {:name, name})
        []
      end

      tls = [sni_fun: names] ++ right

      login = fn request ->
        send(test, {:login, request})
        @ok
      end

      port = FakeStore.start([{tls, [login, @pong, @ok]}])

      assert {:ok, store} = FakeStore.connect("rediss://someone:secret@localhost:#{port}")
      assert :ok = Store.record_kinds(store, "s", [{"a", :async}])
      assert_received {:name, ~c"localhost"}
      assert_received {:login, login}
      assert login =~ "someone"
    end

    test "refuses an address that is not in the certificate", %{right: right} do
      port = FakeStore.start([{right, []}])
      assert refusal("127.0.0.1", port) == @other_name
    end

    @tag skip: @no_ipv6
    test "checks the name, not the address, when it falls back to IPv6", %{right: right} do
      port = FakeStore.start([{right, [@ok, @pong, @ok]}], @ipv6)
      assert {:ok, store} = FakeStore.connect("rediss://:secret@localhost:#{port}")
      assert :ok = Store.record_kinds(store, "s", [{"a", :async}])
    end

    @tag skip: @no_ipv6
    test "refuses another name when it falls back to IPv6", %{wrong: wrong} do
      port = FakeStore.start([{wrong, []}], @ipv6)
      assert refusal("localhost", port) == @other_name
    end

    test "checks the certificate again when it connects again", %{right: right, wrong: wrong} do
      impostor = {wrong, [@ok, "-ERR from the impostor\r\n"]}

      port =
        FakeStore.start([{right, [@ok, @pong, :close]}, impostor, {right, [@ok, "*0\r\n"]}])

      log =
        capture_log(fn ->
          {:ok, store} = FakeStore.connect("rediss://someone:secret@localhost:#{port}")
          assert {:error, :run_not_found} = Store.fetch_meta(store, "s:1:1")
        end)

      assert_clean(log)
    end

    test "a server that answers without TLS is named" do
      port = FakeStore.start([["-ERR unknown command\r\n"]])
      assert refusal("localhost", port) == "what listens there does not speak TLS"
    end
  end

  test "a machine without trusted certificates refuses every server" do
    on_exit(fn ->
      Application.delete_env(:public_key, :cacerts_path)
      :public_key.cacerts_clear()
    end)

    Application.put_env(:public_key, :cacerts_path, ~c"/nonexistent.pem")
    :public_key.cacerts_clear()
    assert refusal("localhost", 1) == "this machine has no trusted certificates to check it with"
  end

  describe "with a real store" do
    @describetag :tls

    test "works by name and by address" do
      TLS.trust(TLS.authority())
      port = TLS.port()

      for url <- [
            TLS.url(),
            "valkeys://LOCALHOST:#{port}",
            "rediss://127.0.0.1:#{port}/3"
          ] do
        assert {:ok, store} = Store.connect(url)
        assert {:error, :run_not_found} = Store.fetch_meta(store, "none:none:1")
      end
    end

    @tag skip: @no_ipv6
    test "works over IPv6" do
      TLS.trust(TLS.authority())
      port = TLS.forward(@ipv6, TLS.port())

      for host <- ["localhost", "[::1]"] do
        assert {:ok, store} = FakeStore.connect("rediss://#{host}:#{port}")
        assert {:error, :run_not_found} = Store.fetch_meta(store, "none:none:1")
      end
    end

    test "gets a lost connection back" do
      TLS.trust(TLS.authority())
      {:ok, store} = Store.connect(TLS.url())
      {:ok, other} = Store.connect(TLS.url())
      id = Redix.command!(store, ["CLIENT", "ID"])

      capture_log(fn ->
        assert Redix.command!(other, ["CLIENT", "KILL", "ID", id]) == 1
        assert {:error, :run_not_found} = Store.fetch_meta(store, "none:none:1")
      end)

      assert Redix.command!(store, ["CLIENT", "ID"]) != id
    end

    test "is refused when its authority is not trusted" do
      assert refusal("localhost", TLS.port()) == @untrusted
      assert refusal("127.0.0.1", TLS.port()) == @untrusted
    end

    test "is refused at an address that is not in its certificate" do
      TLS.trust(TLS.authority())
      ip = {127, 0, 0, 2}
      assert refusal("127.0.0.2", TLS.forward(ip, TLS.port())) == @other_name
    end

    test "a refused login is reported as such" do
      TLS.trust(TLS.authority())

      log =
        capture_log(fn ->
          url = "rediss://someone:secret@localhost:#{TLS.port()}"
          assert {:error, reason} = Store.connect(url)
          assert Store.format_error(reason) =~ "refused the connection: WRONGPASS"
          refute Store.format_error(reason) =~ "secret"
        end)

      assert_clean(log)
    end

    test "a plain URL for it fails and says why" do
      log =
        capture_log(fn ->
          url = "redis://someone:secret@localhost:#{TLS.port()}"
          assert {:error, reason} = Store.connect(url)
          assert Store.format_error(reason) =~ "must start with rediss://, for TLS"
          refute inspect(reason) =~ "secret"
        end)

      assert_clean(log)
    end
  end

  @tag :redis
  test "a TLS URL for a real store without TLS fails within the time limit" do
    port = URI.parse(System.fetch_env!("DEADHEAT_TEST_REDIS_URL")).port
    began = System.monotonic_time(:millisecond)
    assert refusal("localhost", port) =~ ~r/./
    assert System.monotonic_time(:millisecond) - began < 7_000
  end

  # Why there is no TLS connection. Checks that nothing repeats the login.
  defp refusal(host, port) do
    test = self()

    log =
      capture_log(fn ->
        assert {:error, reason} = Store.connect("rediss://someone:secret@#{host}:#{port}")
        refute inspect(reason) =~ "secret"
        send(test, {:message, Store.format_error(reason)})
      end)

    assert_clean(log)
    assert_received {:message, message}

    assert ["", reason] =
             String.split(
               message,
               "cannot make a TLS connection to the store at #{host}:#{port}: "
             )

    reason
  end

  # Redix's own line, "Disconnected from Redis due to error", may be there.
  defp assert_clean(log), do: refute(log =~ ~r/secret|someone|State:|Redix\./)
end
