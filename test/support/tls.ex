defmodule Deadheat.Test.TLS do
  @moduledoc """
  Certificates for the tests, from authorities that no machine trusts.

  The library asks `:public_key` for the trusted certificates and has no setting
  for others. So the tests change what `:public_key` answers, which holds for the
  whole VM: they must not run next to others.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2]

  # The curve is secp256r1.
  @key [key: {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}}, digest: :sha256]

  @doc "The store that `test/support/tls_store.sh` starts, at `localhost`."
  def url, do: System.fetch_env!("DEADHEAT_TEST_TLS_URL")

  def port, do: URI.parse(url()).port

  @doc "The certificate file of the authority behind that store."
  def authority, do: System.fetch_env!("DEADHEAT_TEST_TLS_CA")

  @doc "Trusts only the authorities in this file until the test ends."
  def trust(file) do
    on_exit(fn -> :public_key.cacerts_clear() end)
    :ok = :public_key.cacerts_load(to_charlist(file))
  end

  @doc "The environment that makes another VM trust only the authorities in this file."
  def trust_env(file), do: %{"ERL_AFLAGS" => ~s(-public_key cacerts_path '"#{file}"')}

  @doc """
  Makes a certificate for each host name, and trusts the authorities behind them
  until the test ends. Returns the server options for each.
  """
  def certificates(dir, names) do
    servers = Enum.map(names, &certificate/1)
    authorities = Enum.flat_map(servers, & &1[:cacerts])
    file = Path.join(dir, "ca.pem")
    entries = for der <- authorities, do: {:Certificate, der, :not_encrypted}
    File.write!(file, :public_key.pem_encode(entries))
    trust(file)
    servers
  end

  defp certificate(name) do
    # Extension 2.5.29.17 is the list of names that the certificate is for.
    names = {:Extension, {2, 5, 29, 17}, false, [dNSName: to_charlist(name)]}
    peer = [extensions: [names]] ++ @key
    :public_key.pkix_test_data(%{root: @key, intermediates: [], peer: peer})
  end

  @doc "Another address for a server at 127.0.0.1. Returns its port."
  def forward(ip, port) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: ip])
    {:ok, new_port} = :inet.port(listener)
    start_supervised!({Task, fn -> accept(listener, port) end}, id: listener)
    new_port
  end

  defp accept(listener, port) do
    {:ok, client} = :gen_tcp.accept(listener)
    {:ok, server} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    for {from, to} <- [{client, server}, {server, client}],
        do: spawn_link(fn -> copy(from, to) end)

    accept(listener, port)
  end

  defp copy(from, to) do
    with {:ok, data} <- :gen_tcp.recv(from, 0), :ok <- :gen_tcp.send(to, data) do
      copy(from, to)
    else
      _ -> :gen_tcp.shutdown(to, :write)
    end
  end
end
