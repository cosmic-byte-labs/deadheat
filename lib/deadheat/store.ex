defmodule Deadheat.Store do
  @moduledoc """
  The Redis operations of a lane, as laid down in `docs/store.md`.

  Every function answers a tagged tuple and never raises on a store problem;
  `format_error/1` turns an error reason into a message.
  """

  alias Deadheat.Store.CrashReports
  alias Deadheat.Store.TLS
  alias Deadheat.Store.URL

  @layout "1"
  @run_ttl 604_800
  @branch_ttl 14 * 24 * 60 * 60

  # In milliseconds: for one answer, and for getting a lost connection back.
  @timeout 5_000
  @retry_for 10_000
  @retry_every 100

  # There is no server at the address, or no way to it.
  @unreachable [:nxdomain, :econnrefused, :ehostunreach, :enetunreach, :eaddrnotavail]

  # So that a large batch does not end up in one huge command.
  @files_per_command 500

  @claim """
  local next = redis.call('GET', KEYS[2])
  if not next then return {'gone'} end
  local held = redis.call('HGET', KEYS[3], ARGV[4])
  local i = tonumber(held or next)
  if i >= tonumber(ARGV[3]) then return {'finished'} end
  local batch = redis.call('LINDEX', KEYS[1], i)
  if not batch then return {'gone'} end
  if not held then
    redis.call('INCR', KEYS[2])
    redis.call('HSET', KEYS[3], tostring(i), ARGV[1], ARGV[4], tostring(i))
    redis.call('EXPIRE', KEYS[3], ARGV[2])
  end
  return {'batch', tostring(i), batch}
  """

  @done """
  local id = ARGV[1]
  if string.sub(id, 1, 1) == 'b' then
    if redis.call('HGET', KEYS[1], string.sub(id, 2)) ~= ARGV[2] then return 0 end
  else
    if string.sub(id, 2) ~= ARGV[2] then return 0 end
  end
  if redis.call('HGET', KEYS[2], id) == 'passed' then return 0 end
  redis.call('HSET', KEYS[2], id, ARGV[3])
  redis.call('EXPIRE', KEYS[2], ARGV[4])
  return 1
  """

  @record_durations """
  for i = 2, #ARGV, 2 do
    local old = tonumber(redis.call('HGET', KEYS[1], ARGV[i]))
    local m = tonumber(ARGV[i + 1])
    local new = m
    if old and m * 2 >= old and m <= old * 2 then
      new = math.floor(old + (m - old) / 3 + 0.5)
    end
    redis.call('HSET', KEYS[1], ARGV[i], tostring(new))
  end
  if tonumber(ARGV[1]) > 0 then redis.call('EXPIRE', KEYS[1], ARGV[1]) end
  return (#ARGV - 1) / 2
  """

  @record_lane_time """
  redis.call('HSET', KEYS[1], ARGV[1], ARGV[2])
  redis.call('EXPIRE', KEYS[1], ARGV[3])
  return redis.call('HVALS', KEYS[1])
  """

  @type conn :: pid()
  @type run_key :: String.t()
  @type lane :: pos_integer()

  @type batch :: %{files: [Path.t()], predicted_ms: non_neg_integer()}

  @typedoc """
  What one lane runs besides batches: whole files, and named tests of files that are
  split. The owner of a file also runs the tests that no lane has by name.
  """
  @type share :: %{
          files: [Path.t()],
          pieces: [%{file: Path.t(), tests: [String.t()], owner?: boolean()}],
          predicted_ms: non_neg_integer()
        }

  @typedoc """
  What an earlier attempt of a lane left behind. `held` are the indexes of the batches
  that the lane has claimed and `replay` those of them that have not passed, both in
  claim order. `again?` tells whether the lane claimed or finished anything before.
  """
  @type lane_state :: %{
          held: [non_neg_integer()],
          replay: [non_neg_integer()],
          share_passed?: boolean(),
          again?: boolean()
        }

  @type scope :: :trusted | {:branch, String.t()}

  @typedoc "What a lane finishes: a claimed batch or its fixed share."
  @type unit :: {:batch, index :: non_neg_integer()} | {:share, lane()}

  @type meta :: %{
          suite: String.t(),
          branch: String.t(),
          lanes: pos_integer(),
          batches: non_neg_integer(),
          files: non_neg_integer(),
          files_sha256: String.t(),
          split_ms: non_neg_integer()
        }

  @type reason ::
          Exception.t()
          | {:invalid_url, message :: String.t()}
          | {:no_connection, address :: String.t(), Exception.t() | term()}
          | :run_not_found
          | :run_lost
          | :files_unknown
          | :share_not_found
          | {:unsupported_layout, String.t() | nil}
          | {:malformed, what :: String.t()}

  @doc """
  Connects to the Redis at `url`.

  Fails when the server cannot be reached or refuses the login.
  """
  @spec connect(String.t()) :: {:ok, conn()} | {:error, reason()}
  def connect(url) do
    with {:ok, options, address} <- URL.parse(url),
         {:ok, conn} <- start_connection(options, address),
         {:ok, "PONG"} <- command(conn, ["PING"]) do
      {:ok, conn}
    else
      {:error, message} when is_binary(message) -> {:error, {:invalid_url, message}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_connection(options, address) do
    {:ok, _} = Application.ensure_all_started(:redix)
    CrashReports.silence()

    # A function does not show the password when it is printed.
    options = Keyword.replace_lazy(options, :password, &{:erlang, :apply, [fn -> &1 end, []]})

    options =
      options ++
        [timeout: @timeout, sync_connect: true, backoff_initial: 100, backoff_max: 1_000]

    with {:error, {_, _, %{reason: reason}}} = error when reason in @unreachable <-
           start_redix(options, address) do
      if name?(options[:host]),
        do: start_on_ipv6(options, address, error),
        else: error
    end
  end

  defp name?(host), do: match?({:error, _}, :inet.parse_address(to_charlist(host)))

  # Redix tries only the IPv4 addresses of a name, the deadheat program all of
  # them. Redix keeps the timeout for connecting again, so it must not be what the
  # first attempt has left.
  defp start_on_ipv6(options, address, {:error, {_, _, %{reason: ipv4}}} = error) do
    case start_redix([socket_opts: [:inet6]] ++ options, address) do
      # Few names have an IPv6 address, so the first error says more.
      {:error, {_, _, %{reason: ipv6}}} when ipv6 in @unreachable and ipv4 != :nxdomain -> error
      result -> result
    end
  end

  # A connection that fails takes the process linked to it down, so exits are
  # trapped until it is unlinked. Later failures are errors of the next command.
  defp start_redix(options, address) do
    case TLS.secure(options) do
      {:ok, options} -> start_trapping(options, address)
      {:error, reason} -> {:error, {:no_connection, address, reason}}
    end
  end

  defp start_trapping(options, address) do
    trapping? = Process.flag(:trap_exit, true)

    try do
      case Redix.start_link(options) do
        {:ok, conn} ->
          Process.unlink(conn)
          {:ok, conn}

        {:error, error} ->
          receive do: ({:EXIT, _pid, ^error} -> :ok), after: (0 -> :ok)
          {:error, {:no_connection, address, error}}
      end
    after
      Process.flag(:trap_exit, trapping?)
    end
  end

  @doc "Reads the description of a run and checks that this library understands its layout."
  @spec fetch_meta(conn(), run_key()) :: {:ok, meta()} | {:error, reason()}
  def fetch_meta(conn, run_key) do
    with {:ok, fields} <- fetch_hash(conn, run(run_key, "meta")) do
      case fields do
        meta when meta == %{} -> {:error, :run_not_found}
        %{"layout" => @layout} = meta -> parse_meta(meta)
        meta -> {:error, {:unsupported_layout, meta["layout"]}}
      end
    end
  end

  @doc "Reads the fixed shares of all lanes, lane 1 first."
  @spec fetch_shares(conn(), run_key(), pos_integer()) :: {:ok, [share()]} | {:error, reason()}
  def fetch_shares(conn, run_key, lanes) do
    with {:ok, shares} <-
           command(conn, ["HMGET", run(run_key, "shares") | Enum.to_list(1..lanes)]) do
      if nil in shares,
        do: {:error, :share_not_found},
        else: parse_all(shares, &parse_share/1)
    end
  end

  @doc "Reads all batches, in claim order."
  @spec fetch_plan(conn(), run_key()) :: {:ok, [batch()]} | {:error, reason()}
  def fetch_plan(conn, run_key) do
    with {:ok, plan} <- command(conn, ["LRANGE", run(run_key, "plan"), 0, -1]),
         do: parse_all(plan, &parse_batch(&1, "batch"))
  end

  @doc """
  Claims the next batch of the run for `lane`, unless its index is `limit` or
  higher: the count of batches from the run's description, or less for a lane
  that leaves the rest to others. The answer is then `:finished`.

  A claim that is sent again, as its answer was lost, gets the same batch.
  """
  @spec claim(conn(), run_key(), lane(), non_neg_integer()) ::
          {:ok, {:batch, non_neg_integer(), batch()}} | {:ok, :finished} | {:error, reason()}
  def claim(conn, run_key, lane, limit) do
    claim = "claim:" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    keys = [run(run_key, "plan"), run(run_key, "next"), run(run_key, "holders")]

    case eval(conn, @claim, keys, [lane, @run_ttl, limit, claim]) do
      {:ok, ["finished"]} ->
        {:ok, :finished}

      {:ok, ["gone"]} ->
        {:error, :run_lost}

      {:ok, ["batch", index, json]} ->
        with {:ok, batch} <- parse_batch(json, "batch #{index}") do
          {:ok, {:batch, String.to_integer(index), batch}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Marks a batch or share done.

  Answers `:refused` when `lane` does not hold it or it already passed.
  """
  @spec done(conn(), run_key(), unit(), lane(), :passed | :failed) ::
          {:ok, :applied | :refused} | {:error, reason()}
  def done(conn, run_key, unit, lane, result) do
    keys = [run(run_key, "holders"), run(run_key, "done")]

    case eval(conn, @done, keys, [unit_id(unit), lane, result, @run_ttl]) do
      {:ok, 1} -> {:ok, :applied}
      {:ok, 0} -> {:ok, :refused}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reads what `lane` did in this run before, from which follows what it runs again."
  @spec fetch_lane_state(conn(), run_key(), lane()) :: {:ok, lane_state()} | {:error, reason()}
  def fetch_lane_state(conn, run_key, lane) do
    with {:ok, holders} <- fetch_hash(conn, run(run_key, "holders")),
         {:ok, done} <- fetch_hash(conn, run(run_key, "done")) do
      holder = to_string(lane)
      share = unit_id({:share, lane})

      # The value of a field "claim:<id>" is the index of a batch, not a lane.
      held =
        for {field, ^holder} <- holders, not String.starts_with?(field, "claim:") do
          String.to_integer(field)
        end

      held = Enum.sort(held)

      {:ok,
       %{
         held: held,
         replay: Enum.reject(held, &(done[unit_id({:batch, &1})] == "passed")),
         share_passed?: done[share] == "passed",
         again?: held != [] or is_map_key(done, share)
       }}
    end
  end

  @doc """
  Records how long `lane` ran its tests, in ms.

  The times become the suite's when all `lanes` of the run have recorded theirs, so
  the suite never has those of a part of a run or of two runs.
  """
  @spec record_lane_time(
          conn(),
          String.t(),
          run_key(),
          lane(),
          lanes :: pos_integer(),
          non_neg_integer()
        ) :: :ok | {:error, reason()}
  def record_lane_time(conn, suite, run_key, lane, lanes, ms) do
    # Two commands, as the keys of a run and of a suite can be on different servers.
    case eval(conn, @record_lane_time, [run(run_key, "lane_ms")], [lane, ms, @run_ttl]) do
      {:ok, times} when length(times) == lanes ->
        times = Enum.map(times, &String.to_integer/1)
        pipeline(conn, [["SET", history(suite, "lane_ms"), JSON.encode!(times)]])

      {:ok, _times} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Moves the stored durations a third of the way towards the measured ones (in ms).

  One measured at less than half or more than double its stored value replaces it.
  """
  @spec record_durations(conn(), String.t(), scope(), [{Path.t(), non_neg_integer()}]) ::
          :ok | {:error, reason()}
  def record_durations(conn, suite, scope, durations),
    do: record_ms(conn, scoped(suite, scope, "durations"), scope, durations)

  @doc """
  Records how long tests of a long sync file took, as `record_durations/4` does.

  `planned` are the tests that this lane should have run, or `:all`. What the store
  has of those that did not run is removed.
  """
  @spec record_tests(
          conn(),
          String.t(),
          scope(),
          Path.t(),
          [{String.t(), non_neg_integer()}],
          Enumerable.t(String.t()) | :all
        ) :: :ok | {:error, reason()}
  def record_tests(conn, suite, scope, path, tests, planned) do
    key = scoped(suite, scope, "tests:" <> path)

    with {:ok, known} <-
           if(planned == :all, do: command(conn, ["HKEYS", key]), else: {:ok, planned}),
         ran = Map.new(tests),
         gone = Enum.reject(known, &is_map_key(ran, &1)),
         :ok <- pipeline(conn, in_chunks(gone, &["HDEL", key | &1])),
         do: record_ms(conn, key, scope, tests)
  end

  @doc "Removes what the store has about the tests of sync files that are not long."
  @spec forget_tests(conn(), String.t(), scope(), [Path.t()]) :: :ok | {:error, reason()}
  def forget_tests(conn, suite, scope, paths) do
    keys = Enum.map(paths, &scoped(suite, scope, "tests:" <> &1))
    pipeline(conn, in_chunks(keys, &["DEL" | &1]))
  end

  defp record_ms(conn, key, scope, durations) do
    ttl = if scope == :trusted, do: 0, else: @branch_ttl

    commands =
      for pairs <- pairs(durations), do: eval_command(@record_durations, [key], [ttl | pairs])

    pipeline(conn, commands)
  end

  @doc "Records how ExUnit schedules each file."
  @spec record_kinds(conn(), String.t(), [{Path.t(), :async | :sync | :grouped}]) ::
          :ok | {:error, reason()}
  def record_kinds(conn, suite, kinds) do
    key = history(suite, "kinds")
    pipeline(conn, for(pairs <- pairs(kinds), do: ["HSET", key | pairs]))
  end

  @doc "Adds the files that failed to the branch's failed set and removes those that passed."
  @spec update_failed(conn(), String.t(), String.t(), failed: [Path.t()], passed: [Path.t()]) ::
          :ok | {:error, reason()}
  def update_failed(conn, suite, branch, failed: failed, passed: passed) do
    key = history(suite, "branch:#{branch}:failed")

    case in_chunks(failed, &["SADD", key | &1]) ++ in_chunks(passed, &["SREM", key | &1]) do
      [] -> :ok
      commands -> pipeline(conn, commands ++ [["EXPIRE", key, @branch_ttl]])
    end
  end

  @doc "Describes an error reason for people."
  @spec format_error(reason()) :: String.t()
  def format_error({:invalid_url, message}), do: message

  def format_error({:no_connection, address, %{reason: %Redix.Error{message: message}}}),
    do: "the store at #{address} refused the connection: #{message}"

  def format_error({:no_connection, address, %{reason: :timeout}}),
    do: "the store at #{address} did not answer in #{div(@timeout, 1000)} seconds"

  def format_error({:no_connection, address, %{reason: :closed}}) do
    "the store at #{address} closed the connection without an answer: check whether its URL " <>
      "must start with rediss://, for TLS, or with redis://"
  end

  def format_error({:no_connection, address, {:no_trusted_certificates, _} = reason}),
    do: no_tls(address, TLS.describe(reason))

  def format_error({:no_connection, address, error}) when is_exception(error) do
    case TLS.describe(Map.get(error, :reason)) do
      nil -> "cannot connect to the store at #{address}: #{Exception.message(error)}"
      reason -> no_tls(address, reason)
    end
  end

  # The connection process crashed on what it read.
  def format_error({:no_connection, address, _crash}),
    do: "what listens at #{address} does not answer like a Redis server"

  def format_error(%Redix.ConnectionError{reason: :timeout}),
    do: "the store did not answer in #{div(@timeout, 1000)} seconds"

  def format_error(%Redix.ConnectionError{}),
    do: "the connection to the store was lost and could not be made again"

  def format_error(:run_lost) do
    "the store lost part of the run: it was restarted without its data, or it dropped keys. " <>
      "Run all jobs again to start a new run"
  end

  def format_error(:run_not_found),
    do: "the run was not found in the store: it has expired or was never started"

  def format_error(:files_unknown) do
    "the run does not say which test files it was planned for (files_sha256): it was written " <>
      "by an older deadheat start, or it is damaged. Update deadheat and run all jobs again"
  end

  def format_error(:share_not_found), do: "the run lacks the fixed share of a lane"

  def format_error({:unsupported_layout, layout}) do
    "the run was written in store layout #{layout || "(none)"} but this version of the " <>
      "deadheat library reads layout #{@layout}: update deadheat"
  end

  def format_error({:malformed, what}), do: "the store holds a malformed #{what}"
  def format_error(error) when is_exception(error), do: "store: " <> Exception.message(error)

  defp no_tls(address, reason),
    do: "cannot make a TLS connection to the store at #{address}: #{reason}"

  # Keys

  defp run(run_key, name), do: "deadheat:{#{run_key}}:#{name}"
  defp history(suite, name), do: "deadheat:{#{suite}}:#{name}"

  defp scoped(suite, :trusted, name), do: history(suite, name)
  defp scoped(suite, {:branch, branch}, name), do: history(suite, "branch:#{branch}:#{name}")

  defp unit_id({:batch, index}), do: "b#{index}"
  defp unit_id({:share, lane}), do: "s#{lane}"

  # Values

  defp parse_meta(meta) when not is_map_key(meta, "files_sha256"), do: {:error, :files_unknown}

  defp parse_meta(meta) do
    with %{"suite" => suite, "branch" => branch, "files_sha256" => files_sha256} <- meta,
         %{"lanes" => lanes, "batches" => batches, "files" => files} <- meta,
         %{"split_ms" => split_ms} <- meta,
         {lanes, ""} <- Integer.parse(lanes),
         {batches, ""} <- Integer.parse(batches),
         {files, ""} <- Integer.parse(files),
         {split_ms, ""} <- Integer.parse(split_ms) do
      {:ok,
       %{
         suite: suite,
         branch: branch,
         lanes: lanes,
         batches: batches,
         files: files,
         files_sha256: files_sha256,
         split_ms: split_ms
       }}
    else
      _ -> {:error, {:malformed, "run description"}}
    end
  end

  defp parse_batch(json, what) do
    case JSON.decode(json) do
      {:ok, %{"files" => files, "predicted_ms" => ms}} when is_list(files) and is_integer(ms) ->
        {:ok, %{files: files, predicted_ms: ms}}

      _ ->
        {:error, {:malformed, what}}
    end
  end

  # The field "pieces" is left out when there are none.
  defp parse_share(json) do
    with {:ok, share} <- parse_batch(json, "fixed share"),
         {:ok, pieces} <- parse_all(Map.get(JSON.decode!(json), "pieces", []), &parse_piece/1),
         do: {:ok, Map.put(share, :pieces, pieces)}
  end

  defp parse_piece(%{"file" => file, "tests" => tests, "owner" => owner?}),
    do: {:ok, %{file: file, tests: tests, owner?: owner?}}

  defp parse_piece(_piece), do: {:error, {:malformed, "fixed share"}}

  defp parse_all(values, parse) do
    parsed = Enum.map(values, parse)

    with nil <- Enum.find(parsed, &match?({:error, _}, &1)),
         do: {:ok, Enum.map(parsed, fn {:ok, value} -> value end)}
  end

  defp in_chunks(values, command),
    do: values |> Enum.chunk_every(@files_per_command) |> Enum.map(command)

  # The paths and values of each command, in one flat list per command.
  defp pairs(values) do
    values
    |> Enum.chunk_every(@files_per_command)
    |> Enum.map(fn chunk -> Enum.flat_map(chunk, &Tuple.to_list/1) end)
  end

  # Commands

  defp eval(conn, script, keys, args), do: command(conn, eval_command(script, keys, args))

  defp eval_command(script, keys, args), do: ["EVAL", script, length(keys)] ++ keys ++ args

  defp fetch_hash(conn, key) do
    with {:ok, fields} <- command(conn, ["HGETALL", key]),
         do: {:ok, fields |> Enum.chunk_every(2) |> Map.new(&List.to_tuple/1)}
  end

  defp command(conn, command) do
    request(conn, fn -> Redix.command(conn, command, timeout: @timeout) end)
  end

  defp pipeline(_conn, []), do: :ok

  defp pipeline(conn, commands) do
    with {:ok, results} <-
           request(conn, fn -> Redix.pipeline(conn, commands, timeout: @timeout) end) do
      Enum.find_value(results, :ok, &if(is_exception(&1), do: {:error, &1}))
    end
  end

  # Sends a command again when the connection was closed, until Redix has made a
  # new one. `:closed` means that it was never sent. After `:disconnected` it may
  # have run and only the answer was lost. Sending it again is still right:
  #
  #   * a claim is given the same batch again.
  #   * a done that did apply is refused, so the batch is without history.
  #   * a duration moves a second third towards the same measurement, or already
  #     equals it. It never passes it.
  #   * anything else has the same effect once or twice.
  defp request(conn, fun, deadline \\ nil) do
    result = guard_exit(fun)
    now = System.monotonic_time(:millisecond)
    deadline = deadline || now + @retry_for

    with {:error, %Redix.ConnectionError{reason: reason}} when reason in [:closed, :disconnected] <-
           result,
         true <- now < deadline and Process.alive?(conn) do
      Process.sleep(@retry_every)
      request(conn, fun, deadline)
    else
      _ -> result
    end
  end

  # Redix exits the caller when the connection process is gone.
  defp guard_exit(fun) do
    fun.()
  catch
    :exit, {:redix_exited_during_call, reason} when is_exception(reason) -> {:error, reason}
    :exit, _ -> {:error, %Redix.ConnectionError{reason: :closed}}
  end
end
