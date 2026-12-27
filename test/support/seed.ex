defmodule Deadheat.Test.Seed do
  @moduledoc """
  Stands in for `deadheat start`: writes run keys by hand, as `docs/store.md`
  lays them down, and reads and removes what the tests leave behind.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Deadheat.Test.TLS

  @ttl "604800"

  def url, do: System.fetch_env!("DEADHEAT_TEST_REDIS_URL")

  @doc """
  Connects, and invents a suite whose keys are deleted after the test.

  With the tag `:tls` it is on the store that speaks TLS.
  """
  def setup_suite(context) do
    url = if context[:tls], do: TLS.url(), else: url()
    if context[:tls], do: TLS.trust(TLS.authority())
    suite = "test-#{System.os_time()}-#{System.unique_integer([:positive])}"
    conn = start_supervised!({Redix, url})
    on_exit(fn -> delete_suite(url, suite) end)
    %{conn: conn, suite: suite, run_key: "#{suite}:run:1"}
  end

  @doc """
  Writes a run. `batches` are lists of files, `shares` one list per lane, in which
  `{file, tests, owner?}` is a piece of a file.

  `files` are the files that start found, by default those of the plan. `without`
  names fields to leave out of the run's description. `batches_ms` and `shares_ms`
  are the predicted durations, by default 1000 each. A sync file is long, so that the
  lanes record its tests, when these take more than `split_ms`, by default 30000.
  """
  def run(conn, run_key, opts) do
    batches = Keyword.fetch!(opts, :batches)
    shares = Keyword.fetch!(opts, :shares)
    files = Keyword.get_lazy(opts, :files, fn -> planned(batches ++ shares) end)
    [suite, _, _] = String.split(run_key, ":")

    meta = %{
      "layout" => Keyword.get(opts, :layout, "1"),
      "suite" => suite,
      "branch" => Keyword.get(opts, :branch, "main"),
      "lanes" => length(shares),
      "batches" => length(batches),
      "files" => length(files),
      "files_sha256" => Deadheat.Files.sha256(files),
      "split_ms" => Keyword.get(opts, :split_ms, 30_000),
      "created" => System.os_time(:second)
    }

    plan =
      for {files, ms} <- Enum.zip(batches, opts[:batches_ms] || Stream.cycle([1000])),
          do: JSON.encode!(%{files: files, predicted_ms: ms, failed_first: false})

    shares =
      shares
      |> Enum.zip(opts[:shares_ms] || Stream.cycle([1000]))
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {{files, ms}, lane} ->
        [lane, JSON.encode!(share(files, ms))]
      end)

    meta = Map.drop(meta, Keyword.get(opts, :without, []))
    meta = Enum.flat_map(meta, fn {field, value} -> [field, value] end)

    commands = [
      ["HSET", key(run_key, "meta") | meta],
      ["HSET", key(run_key, "shares") | shares],
      ["SET", key(run_key, "next"), "0"]
      | for(batch <- plan, do: ["RPUSH", key(run_key, "plan"), batch]) ++
          for(name <- ~w(meta plan shares next), do: ["EXPIRE", key(run_key, name), @ttl])
    ]

    {:ok, _} = Redix.transaction_pipeline(conn, commands)
    :ok
  end

  defp planned(units) do
    units
    |> List.flatten()
    |> Enum.map(fn
      {file, _tests, _owner?} -> file
      file -> file
    end)
    |> Enum.uniq()
  end

  # As start does, it leaves out the pieces when there are none.
  defp share(files, ms) do
    {files, pieces} = Enum.split_with(files, &is_binary/1)
    pieces = for {file, tests, owner?} <- pieces, do: %{file: file, tests: tests, owner: owner?}
    share = %{files: files, predicted_ms: ms}
    if pieces == [], do: share, else: Map.put(share, :pieces, pieces)
  end

  def key(scope, name), do: "deadheat:{#{scope}}:#{name}"

  def hash(conn, key) do
    conn |> Redix.command!(["HGETALL", key]) |> Enum.chunk_every(2) |> Map.new(&List.to_tuple/1)
  end

  @doc "Which lane holds each batch, without the claims that `R:holders` also keeps."
  def holders(conn, run_key) do
    conn |> hash(key(run_key, "holders")) |> Map.reject(&match?({"claim:" <> _, _}, &1))
  end

  def set(conn, key), do: conn |> Redix.command!(["SMEMBERS", key]) |> Enum.sort()

  # Suite names hold no glob characters, and both key families start with one.
  defp delete_suite(url, suite) do
    {:ok, conn} = Redix.start_link(url)

    for pattern <- ["deadheat:{#{suite}}:*", "deadheat:{#{suite}:*"],
        key <- Redix.command!(conn, ["KEYS", pattern]),
        do: Redix.command!(conn, ["DEL", key])

    Redix.stop(conn)
  end
end
