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

  In static mode the lane loads the files it is given and uses no store.

  ## Limits

    * ExUnit runs sync modules and async groups only after loading has ended.
      The planner puts files known to hold them in the fixed shares. Unknown
      ones are pulled, never delay a claim, and run at the end of the lane.
    * `:max_failures` is forced to `:infinity`: ExUnit stops reporting modules
      once it is reached.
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
  alias Deadheat.Lane.Loader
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
      gives a warning. As with a failing test, running the lane again would not
      load the batch, so nothing else would keep the run red.
  """
  @spec run_pull(Config.t(), [Path.t()], keyword()) :: {:ok, result()} | {:error, String.t()}
  def run_pull(%Config{mode: :pull} = config, files, opts \\ []) do
    log = claim_log(config)

    result =
      with {:ok, store} <- Store.connect(config.redis_url),
           {:ok, meta} <- Store.fetch_meta(store, config.run_key),
           :ok <- check_meta(meta, config),
           :ok <- check_files(meta, files),
           {:ok, share} <- Store.fetch_share(store, config.run_key, config.lane) do
        {:ok, tracker} = Tracker.start_link(store, config)
        formatters = Keyword.fetch!(ExUnit.configuration(), :formatters)
        ExUnit.configure(formatters: formatters ++ [Formatter], deadheat_tracker: tracker)
        Tracker.watch_registrations(tracker)

        next = fn -> next_batch(store, tracker, config, meta, log) end

        strict? = Keyword.get(opts, :warnings_as_errors, false)
        load = &load_unit(tracker, strict?, &1, &2, &3)

        with {:ok, stats, counts} <-
               run_suite(opts, &load_pulled(&1, {:share, config.lane}, share, next, load)),
             :ok <- Tracker.finish(tracker) do
          {:ok, Map.put(counts, :stats, stats)}
        end
      end

    format_error(result)
  end

  @doc "Runs `paths` as a lane in static mode. Takes `:compiler_options` as `run_pull/3` does."
  @spec run_static([Path.t()], keyword()) :: {:ok, result()} | {:error, String.t()}
  def run_static(paths, opts \\ []) do
    load = fn root ->
      with {:ok, _files, warned?} <- Loader.load(paths, root),
           do: {:ok, %{batches: 0, files: length(paths), warnings?: warned?}}
    end

    result =
      with {:ok, stats, counts} <- run_suite(opts, load) do
        {:ok, Map.put(counts, :stats, stats)}
      end

    format_error(result)
  end

  # Runs the suite while `load` adds files to it.
  defp run_suite(opts, load) do
    # Tests may change the working directory while files are still being loaded.
    root = File.cwd!()
    ExUnit.configure(max_failures: :infinity)
    compiler_options = Keyword.merge(@compiler_options, opts[:compiler_options] || [])
    previous = Code.compiler_options(compiler_options)
    runner = ExUnit.async_run()

    try do
      case load.(root) do
        {:ok, counts} ->
          {:ok, ExUnit.await_run(runner), counts}

        error ->
          Task.shutdown(runner, :brutal_kill)
          error
      end
    after
      Code.compiler_options(previous)
    end
  end

  defp load_pulled(root, share, paths, next, load) do
    with {:ok, warned?} <- load.(share, paths, root),
         do: pull(root, next, load, %{batches: 0, files: length(paths), warnings?: warned?})
  end

  defp pull(root, next, load, counts) do
    with {:ok, {:batch, index, batch}} <- next.(),
         {:ok, warned?} <- load.({:batch, index}, batch.files, root) do
      pull(root, next, load, %{
        batches: counts.batches + 1,
        files: counts.files + length(batch.files),
        warnings?: counts.warnings? or warned?
      })
    else
      {:ok, :finished} -> {:ok, counts}
      error -> error
    end
  end

  defp load_unit(tracker, strict?, unit, paths, root) do
    with {:ok, files, warned?} <- Loader.load(paths, root) do
      Tracker.loaded(tracker, unit, files, strict? and warned?)
      {:ok, warned?}
    end
  end

  defp next_batch(store, tracker, config, meta, log) do
    asked = now()

    with :ok <- Tracker.await_demand(tracker) do
      waited = now() - asked
      active = :erlang.statistics(:total_active_tasks)
      answer = Store.claim(store, config.run_key, config.lane, meta.batches)
      log.(answer, waited, active)
      answer
    end
  end

  # Shows whether a lane hoards batches or stalls while it waits for an idle core.
  defp claim_log(%{debug?: false}), do: fn _answer, _waited, _active -> :ok end

  defp claim_log(%{lane: lane}) do
    started = now()
    # Under its name a test that captures standard error would get the lines.
    stderr = Process.whereis(:standard_error)

    fn answer, waited, active ->
      seconds = Float.round((now() - started) / 1000, 1)

      IO.puts(
        stderr,
        "deadheat: lane #{lane} at #{seconds} s: #{describe_claim(answer)}, waited #{waited} ms, " <>
          "#{active} active tasks on #{System.schedulers_online()} schedulers"
      )
    end
  end

  defp describe_claim({:ok, {:batch, index, %{files: files, predicted_ms: ms}}}),
    do: "claimed batch #{index}, files: #{length(files)}, predicted #{ms} ms"

  defp describe_claim({:ok, :finished}), do: "no batch left"
  defp describe_claim({:error, _reason}), do: "the claim failed"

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

  defp describe({:missing_files, paths}) do
    Enum.map_join(paths, "\n", &"#{&1} is in the plan but does not exist in this checkout")
  end

  defp describe(reason), do: Store.format_error(reason)
end
