defmodule Deadheat.Store.URL do
  @moduledoc """
  Reads the store's URL: `redis://[[user]:password@]host[:port][/database]`, or
  `rediss://` for a connection with TLS. `valkey://` and `valkeys://` mean the same.

  Accepts what the `deadheat` program accepts, or says what is wrong. No
  message repeats the URL, as it may hold a password.
  """

  @max_database 0x7FFF_FFFF_FFFF_FFFF

  @plain ["redis", "valkey"]
  @tls ["rediss", "valkeys"]

  @doc "Returns the options for `Redix.start_link/1` and the address to name in messages."
  @spec parse(String.t()) ::
          {:ok, keyword(), address :: String.t()} | {:error, message :: String.t()}
  def parse(url) do
    with {:ok, uri} <- split(url),
         :ok <- check_scheme(uri.scheme),
         :ok <- check_host(uri),
         :ok <- check_login(uri.userinfo || ""),
         {:ok, database} <- database(uri.path || "") do
      port = uri.port || 6379
      ipv6? = String.contains?(uri.host, ":")

      options =
        [host: uri.host, port: port] ++
          if(uri.scheme in @tls, do: [ssl: true], else: []) ++
          if(database > 0, do: [database: database], else: []) ++
          login(uri.userinfo) ++
          if(ipv6?, do: [socket_opts: [:inet6]], else: [])

      {:ok, options, "#{if ipv6?, do: "[#{uri.host}]", else: uri.host}:#{port}"}
    end
  end

  defp split(url) do
    with {:ok, uri} <- URI.new(url),
         # A password cut short by its own "/", "?" or "#".
         false <- String.contains?("#{uri.path}#{uri.query}#{uri.fragment}", "@") do
      {:ok, uri}
    else
      _ ->
        {:error,
         "the store URL is not valid: special characters in the user name and password must " <>
           "be percent-encoded, for example %2F for /"}
    end
  end

  defp check_scheme(scheme) when scheme in @plain or scheme in @tls, do: :ok

  defp check_scheme(scheme) when scheme in ["unix", "redis+unix", "valkey+unix"],
    do: {:error, "the lanes cannot use a unix socket; use a redis:// URL"}

  defp check_scheme(_),
    do: {:error, "the store URL must start with redis:// or rediss://, as in redis://host:6379"}

  defp check_host(%{host: host}) when host in [nil, ""],
    do: {:error, "the store URL is not valid: the host is missing"}

  defp check_host(%{port: port}) when port != nil and port not in 1..65_535,
    do: {:error, "the store URL is not valid: the port must be between 1 and 65535"}

  defp check_host(%{host: host}) do
    ipv6 = :inet.parse_ipv6strict_address(to_charlist(host))

    cond do
      # Only this spelling of the IPv4 one, as in the deadheat program.
      host == "0.0.0.0" or ipv6 == {:ok, {0, 0, 0, 0, 0, 0, 0, 0}} ->
        {:error, "the store URL is not valid: the host is a wildcard address"}

      # URI takes what follows the "]" for a part of the host.
      String.contains?(host, ":") and ipv6 == {:error, :einval} ->
        {:error, "the store URL is not valid: the IPv6 address is wrong"}

      true ->
        :ok
    end
  end

  defp check_login(userinfo) do
    if userinfo |> URI.decode() |> String.valid?(),
      do: :ok,
      else: {:error, "the store URL is not valid: the user name or password is not valid UTF-8"}
  end

  defp database(path) do
    case path |> String.trim("/") |> Integer.parse() do
      {database, ""} when database in 0..@max_database -> {:ok, database}
      :error when path in ["", "/"] -> {:ok, 0}
      _ -> {:error, "the store URL is not valid: the database must be a number"}
    end
  end

  # A user without a password does not log in, as in the deadheat program.
  defp login(nil), do: []

  defp login(userinfo) do
    case userinfo |> String.split(":", parts: 2) |> Enum.map(&URI.decode/1) do
      [_user, ""] -> []
      ["", password] -> [password: password]
      [user, password] -> [username: user, password: password]
      [_user] -> []
    end
  end
end
