defmodule Deadheat.Lane.Tracker do
  @moduledoc """
  The bookkeeping process of a pulling lane.

  It learns from the lane which units were loaded, from ExUnit how often it will
  run each module, and from the formatter which modules started and finished.
  From that it

    * tells the lane when to claim another batch;
    * marks each batch done and writes its history the moment its last module
      finishes, also while the lane itself is blocked waiting for the suite;
    * marks the share, which passes only once the `after_suite` callbacks have run.

  Once the store or `finish/1` fails it writes nothing more and answers every
  question with that error.
  """

  use GenServer

  alias Deadheat.Config
  alias Deadheat.Lane.Progress
  alias Deadheat.Store

  # In milliseconds: how often to look for an idle core, and for how long.
  @look_every 100
  @longest_look 10_000

  @type error :: Store.reason() | {:unfinished, [Store.unit()]} | :missed_registration

  @typedoc """
  What the plan says about splitting: `ms` is how long the tests of a sync file must
  take together for each of them to be recorded, `pieces` the tests that this lane has
  of each file that is split in this run.
  """
  @type split :: %{ms: non_neg_integer(), pieces: %{Path.t() => Enumerable.t(String.t())}}

  @spec start_link(Store.conn(), Config.t(), split()) :: GenServer.on_start()
  def start_link(store, %Config{} = config, split),
    do: GenServer.start_link(__MODULE__, {store, config, split})

  @doc """
  Makes ExUnit's server report the test modules that register with it.

  A module keeps no trace of `register: false`, and of two modules with one name
  only the last can be asked anything. The registration itself always tells, and
  it is the last word on what ExUnit runs. ExUnit offers no hook for it, so this
  looks at the server's messages with `:sys.install/2`. Should their form ever
  change, nothing is reported and `finish/1` fails.
  """
  @spec watch_registrations(pid()) :: :ok
  def watch_registrations(tracker) do
    :sys.install(ExUnit.Server, {&registration/3, tracker})
  end

  defp registration(tracker, {:in, {:"$gen_call", _from, {:add, async?, group, runs}}}, _extra) do
    with [{module, _parameters} | _] <- runs do
      registered(tracker, module, length(runs), async? and group == nil)
    end

    tracker
  end

  defp registration(tracker, _event, _extra), do: tracker

  @doc "Reports a module that ExUnit is going to run `runs` times."
  @spec registered(pid(), module(), pos_integer(), boolean()) :: :ok
  def registered(tracker, module, runs, async?),
    do: GenServer.cast(tracker, {:registered, module, runs, async?})

  @doc "Reports a module start. Called by the formatter."
  @spec module_started(pid(), module(), integer()) :: :ok
  def module_started(tracker, module, at), do: GenServer.cast(tracker, {:started, module, at})

  @doc "Reports a module finish. Called by the formatter."
  @spec module_finished(pid(), module(), integer(), boolean(), Progress.test_times()) :: :ok
  def module_finished(tracker, module, at, failed?, tests \\ []),
    do: GenServer.cast(tracker, {:finished, module, at, failed?, tests})

  @doc """
  Reports that a unit's files have been loaded.

  With `reject?` the unit is marked failed even when all its tests pass.
  """
  @spec loaded(pid(), Store.unit(), [Progress.loaded_file()], boolean()) :: :ok
  def loaded(tracker, unit, files, reject? \\ false) do
    if reject?, do: GenServer.cast(tracker, {:rejected, unit})
    GenServer.cast(tracker, {:loaded, unit, files})
  end

  @doc """
  Blocks until the lane should claim another batch.

  That is when every async module it has loaded has started and a core is idle.
  With all cores busy a claimed batch would only slow down the ones that run,
  while another lane may have a core to spare. ExUnit has more slots than there
  are cores, so free slots alone do not tell.

  A process that never stops working must not hold the lane up, so it claims in
  any case once it has looked for an idle core for `longest_look` milliseconds.
  """
  @spec await_demand(pid(), non_neg_integer()) :: :ok | {:error, Store.reason()}
  def await_demand(tracker, longest_look \\ @longest_look) do
    with :ok <- GenServer.call(tracker, :await_started, :infinity),
         do: await_core(longest_look)
  end

  defp await_core(time_left) do
    # The calling process is one of the active ones.
    if time_left > 0 and :erlang.statistics(:total_active_tasks) > System.schedulers_online() do
      Process.sleep(@look_every)
      await_core(time_left - @look_every)
    else
      :ok
    end
  end

  @doc """
  Records what is left to record: the share, and batches with modules that never
  registered. To be called after the suite has ended and before the project's
  `after_suite` callbacks run, as the lane may not survive those.

  A share that passed is marked failed until `confirm_share/1`, and its files get
  their history as passed.

  Fails when a unit still has unfinished modules, which happens when a module's
  process was killed. The share then stays failed, also when it passed itself.
  Fails without marking the rest when ExUnit ran modules whose registration was
  not seen, as it could then not tell which never ran.
  """
  @spec finish(pid()) :: :ok | {:error, error()}
  def finish(tracker), do: GenServer.call(tracker, :finish, :infinity)

  @doc """
  Marks the share passed if it did. To be called when the callbacks have run.

  Does nothing when the share was not loaded, as it had passed in an earlier attempt.
  """
  @spec confirm_share(pid()) :: :ok | {:error, error()}
  def confirm_share(tracker), do: GenServer.call(tracker, :confirm_share, :infinity)

  @impl true
  def init({store, config, split}) do
    {:ok,
     %{
       store: store,
       config: config,
       split: split,
       progress: %Progress{},
       rejected: [],
       share_passed?: false,
       waiting: nil,
       error: nil
     }}
  end

  @impl true
  def handle_cast({:rejected, unit}, state) do
    {:noreply, %{state | rejected: [unit | state.rejected]}}
  end

  def handle_cast(event, state) do
    progress =
      case event do
        {:registered, module, runs, async?} ->
          Progress.registered(state.progress, module, runs, async?)

        {:started, module, at} ->
          Progress.started(state.progress, module, at)

        {:finished, module, at, failed?, tests} ->
          Progress.finished(state.progress, module, at, failed?, tests)

        {:loaded, unit, files} ->
          Progress.loaded(state.progress, unit, files)
      end

    batches = for {:batch, _} = unit <- Progress.finished_units(progress), do: unit
    {:noreply, %{state | progress: progress} |> settle(batches) |> answer_waiting()}
  end

  @impl true
  def handle_call(:await_started, from, state) do
    {:noreply, answer_waiting(%{state | waiting: from})}
  end

  # The formatter has stopped by now, so all its events have been handled.
  def handle_call(:finish, _from, state) do
    state =
      if state.error == nil and Progress.missed_registration?(state.progress),
        do: %{state | error: :missed_registration},
        else: state |> settle(Progress.ended_units(state.progress)) |> refuse_unfinished()

    {:reply, if(state.error, do: {:error, state.error}, else: :ok), state}
  end

  def handle_call(:confirm_share, _from, %{store: store, config: config} = state) do
    reply =
      cond do
        state.error -> {:error, state.error}
        state.share_passed? -> confirm(store, config)
        true -> :ok
      end

    {:reply, reply, state}
  end

  defp refuse_unfinished(%{error: nil, progress: %{units: units}} = state) when units != %{},
    do: %{state | error: {:unfinished, Map.keys(units)}}

  defp refuse_unfinished(state), do: state

  # Refused when it did apply but the answer was lost, so that it was sent again.
  defp confirm(store, %{lane: lane} = config) do
    with {:ok, _} <- Store.done(store, config.run_key, {:share, lane}, lane, :passed), do: :ok
  end

  defp answer_waiting(%{waiting: nil} = state), do: state

  defp answer_waiting(state) do
    cond do
      state.error -> reply_waiting(state, {:error, state.error})
      Progress.all_started?(state.progress) -> reply_waiting(state, :ok)
      true -> state
    end
  end

  defp reply_waiting(state, reply) do
    GenServer.reply(state.waiting, reply)
    %{state | waiting: nil}
  end

  defp settle(state, units), do: Enum.reduce(units, state, &settle_unit/2)

  defp settle_unit(_unit, %{error: error} = state) when error != nil, do: state

  defp settle_unit(unit, state) do
    {outcomes, progress} = Progress.pop(state.progress, unit)
    passed? = Enum.all?(outcomes, & &1.passed?) and unit not in state.rejected
    share_passed? = passed? and match?({:share, _}, unit)
    state = %{state | progress: progress, share_passed?: state.share_passed? or share_passed?}
    result = if passed? and not share_passed?, do: :passed, else: :failed

    case mark_done(state, unit, result, outcomes) do
      :ok -> state
      {:error, reason} -> %{state | error: reason}
    end
  end

  defp mark_done(%{store: store, config: config} = state, unit, result, outcomes) do
    case Store.done(store, config.run_key, unit, config.lane, result) do
      {:ok, :applied} -> write_history(state, outcomes)
      {:ok, :refused} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_history(%{store: store, config: config, split: split}, outcomes) do
    %{suite: suite, branch: branch} = config
    scope = if config.trusted?, do: :trusted, else: {:branch, branch}
    kinds = for %{kind: kind, path: path} when kind != nil <- outcomes, do: {path, kind}

    # This lane does not know what a file came to of which it ran a piece.
    {pieces, whole} = Enum.split_with(outcomes, &is_map_key(split.pieces, &1.path))
    {passed, failed} = Enum.split_with(whole, & &1.passed?)
    durations = for %{ms: ms, path: path} when ms != nil <- passed, do: {path, ms}

    {long, short} =
      passed
      |> Enum.filter(&(&1.kind == :sync))
      |> Enum.split_with(&(Enum.sum_by(&1.tests, fn {_, ms} -> ms end) > split.ms))

    tests =
      for(%{path: path, tests: tests} <- long, do: {path, tests, :all}) ++
        for %{path: path, tests: tests, passed?: true} <- pieces,
            do: {path, tests, split.pieces[path]}

    with :ok <- Store.record_durations(store, suite, scope, durations),
         :ok <- record_tests(store, suite, scope, tests),
         :ok <- Store.forget_tests(store, suite, scope, Enum.map(short, & &1.path)),
         :ok <- Store.record_kinds(store, suite, kinds) do
      Store.update_failed(store, suite, branch,
        failed: Enum.map(failed, & &1.path),
        passed: Enum.map(passed, & &1.path)
      )
    end
  end

  defp record_tests(store, suite, scope, files) do
    Enum.find_value(files, :ok, fn {path, tests, planned} ->
      with :ok <- Store.record_tests(store, suite, scope, path, tests, planned), do: nil
    end)
  end
end
