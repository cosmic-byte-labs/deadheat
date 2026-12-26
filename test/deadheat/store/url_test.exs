defmodule Deadheat.Store.URLTest do
  use ExUnit.Case, async: true

  alias Deadheat.Store.URL

  @vectors Path.expand("../../fixtures/store_urls.txt", __DIR__)

  # The deadheat program's parser is held to the same file, in cli/src/url.rs.
  test "agrees with the shared vectors" do
    vectors =
      for {line, number} <- @vectors |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line != "" and not String.starts_with?(line, "#"),
          do: {line, number}

    assert vectors != [], "store_urls.txt has no vectors"

    failures =
      for {line, number} <- vectors, {:error, reason} <- [check(line)] do
        "line #{number}: #{line}\n  #{reason}\n"
      end

    assert failures == [], "store_urls.txt:\n#{failures}"
  end

  test "reads what the deadheat program reads" do
    for {url, expected, address} <- [
          {"redis://cache", [host: "cache", port: 6379], "cache:6379"},
          {"valkey://cache:1/2", [host: "cache", port: 1, database: 2], "cache:1"},
          {"redis://cache/2/", [host: "cache", port: 6379, database: 2], "cache:6379"},
          {"redis://:p%40ss@h", [host: "h", port: 6379, password: "p@ss"], "h:6379"},
          {"redis://me:p:w@h", [host: "h", port: 6379, username: "me", password: "p:w"],
           "h:6379"},
          # Without a password there is no login.
          {"redis://me@h", [host: "h", port: 6379], "h:6379"},
          {"redis://me:@h", [host: "h", port: 6379], "h:6379"},
          {"redis://[::1]:1", [host: "::1", port: 1, socket_opts: [:inet6]], "[::1]:1"},
          {"rediss://:pw@h/2", [host: "h", port: 6379, ssl: true, database: 2, password: "pw"],
           "h:6379"},
          {"valkeys://[::1]", [host: "::1", port: 6379, ssl: true, socket_opts: [:inet6]],
           "[::1]:6379"}
        ] do
      assert URL.parse(url) == {:ok, expected, address}
    end
  end

  test "says what is wrong without repeating the URL" do
    for {url, message} <- [
          {"rediss://:secret@", "the host is missing"},
          {"valkeys://:secret@h:70000", "the port must be"},
          {"rediss://:se#cret@h", "percent-encoded"},
          {"redis+tls://:secret@h", "must start with redis://"},
          {"unix:///run/secret.sock", "cannot use a unix socket"},
          {"http://:secret@h", "must start with redis://"},
          {"secret", "must start with redis://"},
          {"redis:///2", "the host is missing"},
          {"redis://:secret@h:70000", "the port must be"},
          {"redis://:secret@h/secret", "the database must be a number"},
          {"redis://:secret@h/-1", "the database must be a number"},
          {"redis://:secret@h/9223372036854775808", "the database must be a number"},
          {"redis://:secret@[::1]2", "the IPv6 address is wrong"},
          {"redis://:se#cret@h", "percent-encoded"},
          {"redis://secret:12/cret@h", "percent-encoded"},
          {"redis://secret:12#cret@h", "percent-encoded"},
          {"redis://:secret@secret@h", "percent-encoded"},
          {"redis://:secret%ff@h", "not valid UTF-8"},
          {"redis://secret%ff@h", "not valid UTF-8"},
          {"redis://:secret@0.0.0.0", "wildcard address"},
          {"redis://:secret@[::]", "wildcard address"},
          {"redis://[0:0::0]", "wildcard address"}
        ] do
      assert {:error, error} = URL.parse(url)
      assert error =~ message
      refute error =~ "cret"
    end
  end

  # Checks one line of the file, whose header explains the format.
  defp check(line) do
    with {:ok, expected, url} <- read(line) do
      case {expected, URL.parse(url)} do
        {:refused, {:error, _message}} -> :ok
        {:refused, {:ok, options, _}} -> {:error, "accepted, as #{inspect(options)}"}
        {_options, {:error, message}} -> {:error, "refused: #{message}"}
        {expected, {:ok, options, _}} -> compare(expected, options)
      end
    end
  end

  defp compare(expected, options) do
    actual = options |> Map.new() |> Map.update!(:host, &shortest/1)

    if actual == expected,
      do: :ok,
      else: {:error, "expected #{inspect(expected)}\n  but got  #{inspect(actual)}"}
  end

  # The lanes keep an IPv6 address as it was written.
  defp shortest(host) do
    case :inet.parse_ipv6strict_address(to_charlist(host)) do
      {:ok, address} -> address |> :inet.ntoa() |> to_string()
      {:error, :einval} -> host
    end
  end

  defp read(line) do
    bad_escape? = line =~ ~r/\\(?!x[0-7][0-9A-Fa-f])/

    with false <- bad_escape? or line != String.trim(line),
         {:ok, fields} <- fields(line),
         false <- "" in fields,
         {:ok, expected, url} <- fields |> Enum.map(&unescape/1) |> expected() do
      {:ok, expected, url}
    else
      _ -> {:error, "the line is malformed"}
    end
  end

  defp fields("accept | " <> rest), do: {:ok, String.split(rest, " | ", parts: 7)}
  defp fields("refuse | " <> url), do: {:ok, [url]}
  defp fields(_), do: :error

  defp unescape(text) do
    Regex.replace(~r/\\x(..)/, text, fn _, code -> <<String.to_integer(code, 16)>> end)
  end

  defp expected([url]), do: {:ok, :refused, url}

  defp expected([security, host, port, database, user, password, url]) do
    with true <- security in ["plain", "tls"],
         {port, ""} <- Integer.parse(port),
         {database, ""} <- Integer.parse(database) do
      options =
        [host: host, port: port] ++
          if(security == "tls", do: [ssl: true], else: []) ++
          if(database == 0, do: [], else: [database: database]) ++
          if(password == "-", do: [], else: [password: password]) ++
          if("-" in [user, password], do: [], else: [username: user]) ++
          if(host =~ ":", do: [socket_opts: [:inet6]], else: [])

      {:ok, Map.new(options), url}
    end
  end

  defp expected(_), do: :error
end
