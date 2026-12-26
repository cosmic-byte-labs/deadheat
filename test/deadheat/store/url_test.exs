defmodule Deadheat.Store.URLTest do
  use ExUnit.Case, async: true

  alias Deadheat.Store.URL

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
          {"redis://[::1]:1", [host: "::1", port: 1, socket_opts: [:inet6]], "[::1]:1"}
        ] do
      assert URL.parse(url) == {:ok, expected, address}
    end
  end

  test "says what is wrong without repeating the URL" do
    for {url, message} <- [
          {"rediss://:secret@h", "no TLS support"},
          {"valkeys://:secret@h", "no TLS support"},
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
end
