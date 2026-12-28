defmodule Deadheat.Lane do
  @moduledoc """
  Runs one lane of the suite on ExUnit.

  Like `mix test`, the lane starts the runner with `ExUnit.async_run/0` and
  then requires test files. A test module registers itself as it compiles, and
  the runner starts async modules as soon as one of its slots is free. Loading
  ends only at `ExUnit.await_run/1`, so files can be added for as long as there
  are batches to claim.

  In pull mode the lane loads its fixed share, then claims batches one at a
  time: the next one when every module it has loaded has started and it has a
  core to spare, which leaves the rest of the plan to the other lanes.
  `Deadheat.Lane.Tracker` works out when that is and marks finished batches done
  from its own process, so the store is kept up to date while the lane waits for
  the suite to end.

  A lane whose fixed share is heavier than those of others stops claiming early,
  so that all lanes end together: see `Deadheat.Lane.Level`. It then runs its
  share and ends. ExUnit takes no more files by then, so the lane does not come
  back for the batches it left: the other lanes run them.

  A lane that is run again with the same run key repeats what it had not finished:
  its fixed share, unless that passed, and the batches it had claimed that did not
  pass. Then it claims on. What passed is not loaded again.

  In static mode the lane loads the files it is given and uses no store.

  ## Limits

    * Batches that a lane left stay undone when no other lane comes to claim them.
      `deadheat check` then fails the run and names them.

    * `ExUnit.after_suite/1` callbacks run when the outcome of every batch and of
      the share is in the store. Until they have all returned the share counts as
      failed, so one that raises, exits or halts the VM fails the run. As under
      `mix test`, the callbacks after it do not run and the exit status is 1, unless
      it halted the VM. When the lane has failed before, as when a test module never
      finished, they run all the same. The share then stays failed and the lane
      reports its own error.

    * A callback that is registered while tests run, in a test or in `setup_all`, is
      not held back: ExUnit runs it at the end of the suite, before the outcome of
      the share is stored.

    * ExUnit runs sync modules and async groups only after loading has ended.
      The planner puts files known to hold them in the fixed shares. Unknown
      ones are pulled, never delay a claim, and run at the end of the lane.
    * The tests of a sync file that is longer than a lane may be spread over the lanes, see
      `Deadheat.Lane.Piece`. Each of them then runs the `setup_all` of every module
      of which it has a test. Tests that need another test of their file to run
      before them can fail.
    * `:max_failures` is forced to `:infinity`: ExUnit stops reporting modules
      once it is reached, and the lane's time would be too short.
    * A module with `use ExUnit.Case, register: false` never runs, as under
      `mix test`. A batch that holds one is marked done when the suite ends.
    * Compile warnings of a batch that is loaded while tests run can end up in
      the standard error that a test captures.
    * A lane whose tests mostly wait, or keep a database or a browser busy rather
      than the Erlang VM, claims for as long as it has free ExUnit slots. With
      many slots and few files the first lane can claim most of the plan.
    * The project's `:test_paths`, `:test_pattern` and `:test_load_filters` do not
      choose the files. `Deadheat.Files` fails when the default pattern does not
      find the files that they name.
  """

  alias Deadheat.Config
  alias Deadheat.Files
  alias Deadheat.Lane.Formatter
  alias Deadheat.Lane.Level
  alias Deadheat.Lane.Loader
  alias Deadheat.Lane.Piece
  alias Deadheat.Lane.Tracker
  alias Deadheat.Store

  @compiler_options [docs: false, debug_info: false, infer_signatures: false]

  @type result :: %{
          stats: ExUnit.suite_result(),
          batches: non_neg_integer(),
          files: non_neg_integer(),
          warnings?: boolean()
        }

  @doc """
  Runs the lane in pull mode.

  `files` are the test files this lane finds. The plan decides which of them it
  runs, but the lane fails when the run was planned for other files.

  ExUnit must be started and configured with `autorun: false`, and the test
  helpers required. The result tells whether test files gave compile warnings.

  Options:

    * `:compiler_options` - apply to the test files, on top of what `mix test` uses
    * `:warnings_as_errors` - marks a batch or share failed when one of its files
      gives a warning. As with a failing test, `deadheat check` then fails, and the
      lane repeats the batch or share when it is run again.
  """
  @spec run_pull(Config.t(), [Path.t()], keyword()) :: {:ok, result()} | {:error, String.t()}
  def run_pull(%Config{mode: :pull} = config, files, opts \\ []) do
    log = claim_log(config)

    result =
      with {:ok, store} <- Store.connect(config.redis_url),
           {:ok, meta} <- Store.fetch_meta(store, config.run_key),
           :ok <- check_meta(meta, config),
           :ok <- check_files(meta, files),
           {:ok, shares} <- Store.fetch_shares(store, config.run_key, meta.lanes),
           {:ok, plan} <- Store.fetch_plan(store, config.run_key),
           :ok <- check_plan(meta, plan),
           {:ok, state} <- Store.fetch_lane_state(store, config.run_key, config.lane) do
        pieces = Piece.of_lane(shares, config.lane)
        split = %{ms: meta.split_ms, pieces: Map.new(pieces, &{&1.file, &1.tests})}
        {:ok, tracker} = Tracker.start_link(store, config, split)
        configuration = ExUnit.configuration()

        ExUnit.configure(
          formatters: Keyword.fetch!(configuration, :formatters) ++ [Formatter],
          deadheat_tracker: tracker
        )

        Tracker.watch_registrations(tracker)

        share = Enum.at(shares, config.lane - 1)
        shares_ms = Enum.map(shares, & &1.predicted_ms)
        max_cases = Keyword.fetch!(configuration, :max_cases)
        strict? = Keyword.get(opts, :warnings_as_errors, false)
        root = File.cwd!()
        predictions = Enum.map(plan, & &1.predicted_ms)
        limit = Level.limit(predictions, shares_ms, share.predicted_ms, max_cases)

        lane = %{
          claim: fn -> Store.claim(store, config.run_key, config.lane, limit) end,
          await_demand: fn -> Tracker.await_demand(tracker) end,
          load: &load_unit(tracker, strict?, &1, Loader.load(&2, root)),
          log: log,
          limited?: limit < meta.batches
        }

        load_share = fn ->
          loaded = load_share(pieces, share.files, root)
          load_unit(tracker, strict?, {:share, config.lane}, loaded)
        end

        # The tracker never hears of a share that had passed, so it leaves it alone.
        {load_share, files} =
          if state.share_passed?,
            do: {fn -> {:ok, false} end, []},
            else: {load_share, pieces ++ share.files}

        replay = Enum.map(state.replay, &{&1, Enum.fetch!(plan, &1)})
        load = fn -> load_all(lane, load_share, files, replay) end
        record_time = fn ms -> record_time(store, config, state.again?, ms) end

        with {:ok, result} <- run_holding_callbacks(opts, load),
             do: finish(tracker, record_time, result)
      end

    format_error(result)
  end

  # The share is loaded first, but ExUnit holds its files back until loading ends.
  defp load_all(lane, load_share, files, replay) do
    with {:ok, warned?} <- load_share.(),
         {:ok, counts} <- replay(lane, replay, count(files, warned?)),
         do: pull(lane, counts)
  end

  defp load_share(pieces, files, root) do
    with {:ok, split, warns?} <- Piece.load(pieces, root),
         {:ok, whole, warned?} <- Loader.load(files, root),
         do: {:ok, split ++ whole, warns? or warned?}
  end

  # Runs the suite without its `after_suite` callbacks and returns them, as the lane
  # has yet to record what the tests did. Test files can register some too, so they
  # are taken when all files are loaded, which is before ExUnit looks for them.
  defp run_holding_callbacks(opts, load) do
    started = now()

    result =
      run_suite(opts, fn ->
        with {:ok, counts} <- load.() do
          callbacks = Application.fetch_env!(:ex_unit, :after_suite)
          ExUnit.configure(after_suite: [])
          {:ok, Map.put(counts, :after_suite, callbacks)}
        end
      end)

    with {:ok, result} <- result, do: {:ok, Map.put(result, :ms, now() - started)}
  end

  # Records everything before the callbacks, as one that raises ends the lane.
  defp finish(tracker, record_time, result) do
    {%{after_suite: callbacks, ms: ms}, result} = Map.split(result, [:after_suite, :ms])

    with :ok <- Tracker.finish(tracker),
         :ok <- record_time.(ms) do
      run_callbacks(callbacks, result.stats)
      with :ok <- Tracker.confirm_share(tracker), do: {:ok, result}
    else
      error ->
        run_callbacks_apart(callbacks, result.stats)
        error
    end
  end

  # The next start step splits files that take longer than the lanes did. A lane that
  # is run again does only what had not passed, so its time would say too little.
  # Failed tests do not matter: they end no suite early, as `run_suite/2` lifts
  # `:max_failures`. A suite with an unfinished module does not get here.
  defp record_time(_store, _config, true, _ms), do: :ok

  defp record_time(store, config, _again?, ms) do
    %{suite: suite, run_key: run_key, lane: lane, lanes: lanes} = config
    Store.record_lane_time(store, suite, run_key, lane, lanes, ms)
  end

  # In a linked task, as ExUnit runs them. In the lane's own process one that exits
  # with `:normal` would end the lane with status 0.
  defp run_callbacks(callbacks, stats) do
    fn -> Enum.each(callbacks, & &1.(stats)) end |> Task.async() |> Task.await(:infinity)
  end

  # For a lane that has failed already. One that raises is shown but does not end the
  # lane, which would hide the lane's own error.
  defp run_callbacks_apart(callbacks, stats) do
    {_pid, ref} = spawn_monitor(fn -> run_callbacks(callbacks, stats) end)

    receive do
      {:DOWN, ^ref, _, _, :normal} ->
        :ok

      {:DOWN, ^ref, _, _, reason} ->
        IO.puts(:stderr, "** (EXIT) " <> Exception.format_exit(reason))
    end
  end

  @doc "Runs `paths` as a lane in static mode. Takes `:compiler_options` as `run_pull/3` does."
  @spec run_static([Path.t()], keyword()) :: {:ok, result()} | {:error, String.t()}
  def run_static(paths, opts \\ []) do
    root = File.cwd!()

    load = fn ->
      with {:ok, _files, warned?} <- Loader.load(paths, root),
           do: {:ok, count(paths, warned?)}
    end

    opts |> run_suite(load) |> format_error()
  end

  # Runs the suite while `load` adds files to it. `load` must not depend on the
  # working directory, which tests may change in the meantime.
  defp run_suite(opts, load) do
    ExUnit.configure(max_failures: :infinity)
    compiler_options = Keyword.merge(@compiler_options, opts[:compiler_options] || [])
    previous = Code.compiler_options(compiler_options)
    runner = ExUnit.async_run()

    try do
      case load.() do
        {:ok, counts} ->
          {:ok, Map.put(counts, :stats, ExUnit.await_run(runner))}

        error ->
          Task.shutdown(runner, :brutal_kill)
          error
      end
    after
      Code.compiler_options(previous)
    end
  end

  # Loads the batches that an earlier attempt of this lane claimed and that did not
  # pass, at the pace at which the lane claims others.
  defp replay(_lane, [], counts), do: {:ok, counts}

  defp replay(lane, [{index, batch} | rest], counts) do
    asked = now()

    with :ok <- lane.await_demand.(),
         active = :erlang.statistics(:total_active_tasks),
         lane.log.("repeats " <> describe_batch(index, batch), now() - asked, active),
         {:ok, counts} <- load_batch(lane, index, batch, counts),
         do: replay(lane, rest, counts)
  end

  defp pull(lane, counts) do
    asked = now()

    with :ok <- lane.await_demand.(),
         {:ok, {:batch, index, batch}} <- log_claim(lane, now() - asked),
         {:ok, counts} <- load_batch(lane, index, batch, counts) do
      pull(lane, counts)
    else
      {:ok, :finished} -> {:ok, counts}
      error -> error
    end
  end

  defp load_batch(lane, index, %{files: files}, counts) do
    with {:ok, warned?} <- lane.load.({:batch, index}, files) do
      {:ok,
       %{
         batches: counts.batches + 1,
         files: counts.files + length(files),
         warnings?: counts.warnings? or warned?
       }}
    end
  end

  defp count(files, warned?), do: %{batches: 0, files: length(files), warnings?: warned?}

  defp load_unit(tracker, strict?, unit, loaded) do
    with {:ok, files, warned?} <- loaded do
      Tracker.loaded(tracker, unit, files, strict? and warned?)
      {:ok, warned?}
    end
  end

  defp log_claim(lane, waited) do
    active = :erlang.statistics(:total_active_tasks)
    answer = lane.claim.()
    lane.log.(describe_claim(answer, lane.limited?), waited, active)
    answer
  end

  # Shows whether a lane hoards batches or stalls while it waits for an idle core.
  defp claim_log(%{debug?: false}), do: fn _claim, _waited, _active -> :ok end

  defp claim_log(%{lane: lane}) do
    started = now()
    # Under its name a test that captures standard error would get the lines.
    stderr = Process.whereis(:standard_error)

    fn claim, waited, active ->
      seconds = Float.round((now() - started) / 1000, 1)

      IO.puts(
        stderr,
        "deadheat: lane #{lane} at #{seconds} s: #{claim}, waited #{waited} ms, " <>
          "#{active} active tasks on #{System.schedulers_online()} schedulers"
      )
    end
  end

  defp describe_claim({:ok, {:batch, index, batch}}, _limited?),
    do: "claimed " <> describe_batch(index, batch)

  defp describe_claim({:ok, :finished}, true), do: "left the rest to the other lanes"
  defp describe_claim({:ok, :finished}, false), do: "no batch left"
  defp describe_claim({:error, _reason}, _limited?), do: "the claim failed"

  defp describe_batch(index, %{files: files, predicted_ms: ms}),
    do: "batch #{index}, files: #{length(files)}, predicted #{ms} ms"

  defp now, do: System.monotonic_time(:millisecond)

  # A lane that disagrees with the start step would leave tests out or write
  # history where the planner never looks.
  defp check_meta(meta, config) do
    Enum.find_value([:lanes, :suite, :branch], :ok, fn field ->
      planned = Map.fetch!(meta, field)
      given = Map.fetch!(config, field)
      if planned != given, do: {:error, {:mismatch, field, planned, given}}
    end)
  end

  defp check_files(meta, files) do
    if Files.sha256(files) == meta.files_sha256,
      do: :ok,
      else: {:error, {:other_files, meta.files, length(files)}}
  end

  defp check_plan(%{batches: batches}, plan) when length(plan) == batches, do: :ok
  defp check_plan(_meta, _plan), do: {:error, :run_lost}

  defp format_error({:ok, result}), do: {:ok, result}
  defp format_error(:error), do: {:error, "a test file could not be loaded"}
  defp format_error({:error, reason}), do: {:error, describe(reason)}

  defp describe({:mismatch, field, planned, given}) do
    "the run was started with #{field} #{inspect(planned)} but this lane has #{inspect(given)}: " <>
      "give deadheat start and the lanes the same settings"
  end

  defp describe({:other_files, planned, found}) do
    "deadheat start planned other test files than this lane finds " <>
      "(#{planned} planned, #{found} found), so tests could be left out. No batch was claimed.\n" <>
      "  Start and the lanes must run in the same directory of the same checkout. Give " <>
      ~s{"deadheat start" and "mix deadheat.test" the same patterns or file list (--files-from).}
  end

  defp describe({:unfinished, units}) do
    names = Enum.map_join(units, ", ", fn {kind, number} -> "#{kind} #{number}" end)
    "the suite ended before every test module had finished: #{names}"
  end

  defp describe(:missed_registration) do
    "ExUnit ran test modules that Deadheat did not see it register, so it cannot tell " <>
      "whether all have run. This version of Deadheat does not support Elixir #{System.version()}"
  end

  defp describe({:not_split, module}) do
    "the tests of #{inspect(module)} that other lanes run could not be taken out. This " <>
      "version of Deadheat does not support Elixir #{System.version()}"
  end

  defp describe({:missing_files, paths}) do
    Enum.map_join(paths, "\n", &"#{&1} is in the plan but does not exist in this checkout")
  end

  defp describe(reason), do: Store.format_error(reason)
end
