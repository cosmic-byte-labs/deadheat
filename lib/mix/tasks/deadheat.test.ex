defmodule Mix.Tasks.Deadheat.Test do
  @shortdoc "Runs one lane of the test suite"

  @moduledoc """
  Runs one lane of the project's test suite.

      MIX_ENV=test DEADHEAT_MODE=pull DEADHEAT_RUN_KEY=default:123:1 \\
        DEADHEAT_LANE=1 DEADHEAT_LANES=3 DEADHEAT_REDIS_URL=redis://localhost \\
        DEADHEAT_BRANCH=main mix deadheat.test

  In `pull` mode the lane claims batches of the plan that `deadheat start`
  wrote. In `static` mode it runs its part of a fixed split of the test files.

  In both modes the lane finds the test files as `deadheat start` does, so give
  both the same patterns or file list:

      mix deadheat.test "test/api/**/*_test.exs"
      git ls-files "*_test.exs" | mix deadheat.test --files-from -

  The default is `test/**/*_test.exs`. The lane fails when `mix test` would run
  other files than that in this project, because of `:test_paths` for example. In
  `pull` mode it also fails when the plan was made for other files than it finds.

  Everything else about the run is read from the environment, see
  `Deadheat.Config`. The task must run in the test environment: set
  `MIX_ENV=test` or add `preferred_envs: ["deadheat.test": :test]` to `def cli`
  in `mix.exs`.

  ## Options

  These work as in `mix test`, whose other options are not supported:

    * `--exclude`, `--include`, `--only` - choose tests by their tags. Every file
      is still loaded. A lane may be left without any test, so other than in
      `mix test` that is no error with `--only`
    * `--max-cases`, `--seed`
    * `--warnings-as-errors` - fails the lane when a test file or a test helper
      gives a compile warning. Batches with such files are marked failed

  Give all lanes of one run the same options. Nothing checks this, and a test
  that is excluded in the lane that gets its file does not run at all. Jobs that
  choose other tests need their own suite name (`DEADHEAT_SUITE`), as their files
  take another time.

  ## Long sync files

  When the tests of a sync file took more than 30 seconds together, and longer than the
  lanes ran, the next plan may spread them over the lanes (`deadheat start
  --split-tests off` prevents it). This lane then runs only its own tests of the file and
  does not mention the others. `setup_all` runs on each of these lanes, and a test
  that needs another test of the file to run before it can fail.

  ## Running a lane again

  A lane that failed in `pull` mode can be run again with the same run key, as GitHub's
  "Re-run failed jobs" does. It repeats the batches it had claimed that did not pass,
  and its fixed share if that did not pass. What passed does not run again.

  ## Umbrella projects

  Run `deadheat start` and `mix deadheat.test` in the directory of each
  application, with a suite name of its own. At the root the task fails.

  ## Exit status

  2 when a test failed and 1 when the lane could not do its work. With
  `--warnings-as-errors`, warnings make it 1 when all tests passed and 3 when not.
  As in `mix test` it is 1 when an `ExUnit.after_suite/1` callback raises, also when
  tests failed. In `pull` mode `deadheat check` then fails as well.

  ## Seeing what a lane claims

  When `DEADHEAT_DEBUG` is set, a lane in `pull` mode prints a line to standard
  error for each claim, and for each batch that it repeats:

      deadheat: lane 1 at 12.3 s: claimed batch 7, files: 4, predicted 5000 ms, waited 210 ms, 9 active tasks on 16 schedulers

  That is the time since the lane started, the batch, and how long the lane
  waited until it had started all its async modules and had a core to spare. A
  lane that hoards claims many batches with short waits. Waits of 10 seconds with
  more active tasks than schedulers mean that something never stops working.

  A lane whose fixed share is heavier than others may print "left the rest to the
  other lanes". It stops claiming so that all lanes end together, runs its share and
  ends. It does not come back for the batches it left, so when it runs without the
  other lanes, those batches do not run and `deadheat check` fails.
  """

  use Mix.Task

  alias Deadheat.Config
  alias Deadheat.Files
  alias Deadheat.Lane
  alias Deadheat.Static

  @failure_status 2
  @options [
    exclude: :keep,
    files_from: :string,
    include: :keep,
    max_cases: :integer,
    only: :keep,
    seed: :integer,
    warnings_as_errors: :boolean
  ]

  @impl true
  def run(args) do
    {opts, patterns} = parse_options(args)
    {list, opts} = Keyword.pop(opts, :files_from)
    {strict?, opts} = Keyword.pop(opts, :warnings_as_errors, false)
    _ = Mix.Project.get!()
    project = Mix.Project.config()
    check_environment()
    check_umbrella()

    config =
      case Config.from_env(System.get_env()) do
        {:ok, config} -> config
        {:error, message} -> Mix.raise("deadheat: " <> message)
      end

    # Before anything else, as it may read standard input.
    files = find_files(patterns, list, project)
    helper_warned? = start_project(project[:test_paths] || ["test"], ex_unit_options(opts))

    # Tests may change the shell.
    shell = Mix.shell()

    result =
      run_lane(config, files,
        compiler_options: project[:test_elixirc_options] || [],
        warnings_as_errors: strict?
      )

    Mix.shell(shell)

    case result do
      {:ok, result} -> report(config, result, strict? and (result.warnings? or helper_warned?))
      {:error, message} -> Mix.raise("deadheat: lane #{config.lane} failed: #{message}")
    end
  end

  defp parse_options(args) do
    supported = Enum.map(@options, fn {name, _type} -> "--" <> dashed(name) end)
    {_opts, _patterns, invalid} = OptionParser.parse(args, strict: @options)

    # `parse!/2` calls these unknown, but people know them from `mix test`.
    for {flag, _value} <- invalid, flag not in supported do
      Mix.raise(
        "deadheat: the option #{flag} is not supported. " <>
          ~s("mix deadheat.test" takes #{Enum.join(supported, ", ")})
      )
    end

    OptionParser.parse!(args, strict: @options)
  end

  defp dashed(name), do: name |> Atom.to_string() |> String.replace("_", "-")

  # `mix test` runs in every application of an umbrella. Here each needs its own
  # plan, and one set of environment variables names only one.
  defp check_umbrella do
    if Mix.Project.umbrella?() do
      Mix.raise(
        ~s(deadheat: this is the root of an umbrella project. Run "deadheat start" and ) <>
          ~s("mix deadheat.test" in the directory of each application, with a suite name ) <>
          "of its own (DEADHEAT_SUITE)"
      )
    end
  end

  # What `mix test` makes of its filters.
  defp ex_unit_options(opts) do
    {filters, opts} = Keyword.split(opts, [:exclude, :include, :only])
    [exclude, include, only] = for name <- [:exclude, :include, :only], do: filters(filters, name)
    exclude = if only == [], do: exclude, else: [:test | exclude]
    given = Enum.reject([exclude: exclude, include: only ++ include], &match?({_, []}, &1))
    [autorun: false] ++ given ++ opts
  end

  defp filters(opts, name), do: opts |> Keyword.get_values(name) |> ExUnit.Filters.parse()

  defp check_environment do
    if System.get_env("MIX_ENV") == nil and Mix.env() != :test do
      Mix.raise(
        ~s("mix deadheat.test" is running in the "#{Mix.env()}" environment: set MIX_ENV=test ) <>
          ~s(or add "deadheat.test": :test to :preferred_envs in "def cli" of your mix.exs)
      )
    end
  end

  # As `mix test` does it: ExUnit is configured again after the test helpers,
  # so that the options given here win. Only the excludes of both apply. Tells
  # whether a helper gave a warning.
  defp start_project(test_paths, ex_unit_opts) do
    Application.ensure_loaded(:ex_unit)
    Mix.Task.run("compile", [])
    Mix.Task.run("app.start", [])

    ExUnit.configure(ex_unit_opts)
    warned? = test_paths |> Enum.map(&require_test_helper/1) |> Enum.any?()
    excluded = List.wrap(Application.get_env(:ex_unit, :exclude, []))
    ExUnit.configure(Keyword.replace_lazy(ex_unit_opts, :exclude, &Enum.uniq(&1 ++ excluded)))
    {:ok, _} = Application.ensure_all_started(:ex_unit)
    warned?
  end

  defp require_test_helper(dir) do
    file = Path.join(dir, "test_helper.exs")

    if File.exists?(file) do
      {_modules, warnings} =
        Code.with_diagnostics([log: true], fn -> Code.require_file(file) end)

      warnings != []
    else
      Mix.raise("cannot run tests because test helper file #{inspect(file)} does not exist")
    end
  end

  defp find_files(patterns, list, project) do
    case Files.collect(patterns, list, project) do
      {:ok, files} -> files
      {:error, message} -> Mix.raise("deadheat: " <> message)
    end
  end

  defp run_lane(%{mode: :pull} = config, files, opts), do: Lane.run_pull(config, files, opts)

  defp run_lane(%{mode: :static} = config, files, opts),
    do: files |> Static.files(config.lane, config.lanes) |> Lane.run_static(opts)

  defp report(config, result, rejected?) do
    Mix.shell().info(
      "deadheat: lane #{config.lane}/#{config.lanes} (#{config.mode}) ran " <>
        "#{count(result.batches, "batch", "batches")}, #{count(result.files, "file", "files")}"
    )

    if rejected?,
      do: Mix.shell().error("deadheat: test files gave warnings (--warnings-as-errors)")

    case {result.stats.failures > 0, rejected?} do
      {false, false} -> :ok
      {false, true} -> exit_with(1)
      {true, false} -> exit_with(@failure_status)
      {true, true} -> exit_with(@failure_status + 1)
    end
  end

  defp exit_with(status), do: System.at_exit(fn _ -> exit({:shutdown, status}) end)

  defp count(1, one, _many), do: "1 #{one}"
  defp count(number, _one, many), do: "#{number} #{many}"
end
