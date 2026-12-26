defmodule Deadheat.Store.TLS do
  @moduledoc """
  The TLS side of a store connection, for `rediss://` and `valkeys://` URLs.

  The server must prove that it is the host of the URL, with a certificate from
  an authority that the operating system trusts. No setting turns that off.
  """

  # As many certificates between the server's and the authority's as the deadheat
  # program allows.
  @depth 6

  @doc """
  Completes options for `Redix.start_link/1` that have `ssl: true`.

  Others are returned as they are.
  """
  @spec secure(keyword()) :: {:ok, keyword()} | {:error, {:no_trusted_certificates, term()}}
  def secure(options) do
    if options[:ssl] do
      with {:ok, certificates} <- trusted_certificates() do
        ipv6? = :inet6 in Keyword.get(options, :socket_opts, [])
        socket_opts = family(ipv6?) ++ checks(options[:host]) ++ [cacerts: certificates]
        {:ok, Keyword.put(options, :socket_opts, socket_opts)}
      end
    else
      {:ok, options}
    end
  end

  @doc "Says why there is no TLS connection, or `nil` when TLS is not the reason."
  @spec describe(term()) :: String.t() | nil
  def describe({:tls_alert, {alert, details}}) do
    details = to_string(details)

    cond do
      alert == :unknown_ca or details =~ "selfsigned_peer" ->
        "its certificate is not signed by an authority that this machine trusts"

      details =~ "hostname_check_failed" ->
        "its certificate is not valid for this host name"

      alert == :certificate_expired ->
        "its certificate has expired or is not valid yet"

      alert == :certificate_required ->
        "it asks for a client certificate, which is not supported"

      details =~ "unsupported_record_type" ->
        "what listens there does not speak TLS"

      true ->
        alert |> to_string() |> String.replace("_", " ")
    end
  end

  def describe({:no_trusted_certificates, _}),
    do: "this machine has no trusted certificates to check it with"

  def describe(_), do: nil

  # Redix takes only pairs next to `ssl: true`, so not `:inet6`.
  defp family(true), do: [tcp_module: :inet6_tcp]
  defp family(false), do: []

  # The name is that of the URL, whatever address it leads to.
  defp checks(host) do
    host = to_charlist(host)

    [verify: :verify_peer, depth: @depth, customize_hostname_check: match(), log_level: :none] ++
      case :inet.parse_strict_address(host) do
        {:ok, address} -> check_address(address)
        {:error, :einval} -> [server_name_indication: :string.trim(host, :trailing, ~c".")]
      end
  end

  defp match, do: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]

  # TLS has no server name indication for an address, and OTP then checks only who
  # signed the certificate. So the address in it is checked here.
  defp check_address(address) do
    [server_name_indication: :disable, verify_fun: {&check_address/3, address}]
  end

  defp check_address(certificate, :valid_peer, address) do
    if :public_key.pkix_verify_hostname(certificate, [ip: address], match()),
      do: {:valid, address},
      else: {:fail, {:bad_cert, :hostname_check_failed}}
  end

  defp check_address(_certificate, :valid, address), do: {:valid, address}
  defp check_address(_certificate, {:bad_cert, _} = reason, _address), do: {:fail, reason}
  defp check_address(_certificate, {:extension, _}, address), do: {:unknown, address}

  defp trusted_certificates do
    {:ok, :public_key.cacerts_get()}
  rescue
    error -> {:error, {:no_trusted_certificates, error}}
  end
end
