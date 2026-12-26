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
  `Deadheat.Config`. The options `--max-cases` and `--seed` work as in
  `mix test`; its other options are not supported.

  The exit status is 2 when a test failed and 1 when the lane could not do its
  work.

  The task must run in the test environment: set `MIX_ENV=test` or add
  `preferred_envs: ["deadheat.test": :test]` to `def cli` in `mix.exs`.
  """

  use Mix.Task

  alias Deadheat.Config
  alias Deadheat.Files
  alias Deadheat.Lane
  alias Deadheat.Static

  @failure_status 2
  @options [max_cases: :integer, seed: :integer, files_from: :string]

  @impl true
  def run(args) do
    {opts, patterns} = OptionParser.parse!(args, strict: @options)
    {list, opts} = Keyword.pop(opts, :files_from)
    _ = Mix.Project.get!()
    project = Mix.Project.config()
    check_environment()

    config =
      case Config.from_env(System.get_env()) do
        {:ok, config} -> config
        {:error, message} -> Mix.raise("deadheat: " <> message)
      end

    # Before anything else, as it may read standard input.
    files = find_files(patterns, list, project)
    start_project(project[:test_paths] || ["test"], opts)

    # Tests may change the shell.
    shell = Mix.shell()
    result = run_lane(config, files, project[:test_elixirc_options] || [])
    Mix.shell(shell)

    case result do
      {:ok, result} -> report(config, result)
      {:error, message} -> Mix.raise("deadheat: lane #{config.lane} failed: #{message}")
    end
  end

  defp check_environment do
    if System.get_env("MIX_ENV") == nil and Mix.env() != :test do
      Mix.raise(
        ~s("mix deadheat.test" is running in the "#{Mix.env()}" environment: set MIX_ENV=test ) <>
          ~s(or add "deadheat.test": :test to :preferred_envs in "def cli" of your mix.exs)
      )
    end
  end

  # As `mix test` does it: ExUnit is configured again after the test helpers,
  # so that the options given here win.
  defp start_project(test_paths, opts) do
    Application.ensure_loaded(:ex_unit)
    Mix.Task.run("compile", [])
    Mix.Task.run("app.start", [])

    ex_unit_opts = [autorun: false] ++ opts
    ExUnit.configure(ex_unit_opts)
    Enum.each(test_paths, &require_test_helper/1)
    ExUnit.configure(ex_unit_opts)
    {:ok, _} = Application.ensure_all_started(:ex_unit)
  end

  defp require_test_helper(dir) do
    file = Path.join(dir, "test_helper.exs")

    if File.exists?(file) do
      Code.require_file(file)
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

  defp run_lane(%{mode: :pull} = config, files, compiler_options),
    do: Lane.run_pull(config, files, compiler_options)

  defp run_lane(%{mode: :static} = config, files, compiler_options),
    do: files |> Static.files(config.lane, config.lanes) |> Lane.run_static(compiler_options)

  defp report(config, result) do
    Mix.shell().info(
      "deadheat: lane #{config.lane}/#{config.lanes} (#{config.mode}) ran " <>
        "#{count(result.batches, "batch", "batches")}, #{count(result.files, "file", "files")}"
    )

    if result.stats.failures > 0 do
      System.at_exit(fn _ -> exit({:shutdown, @failure_status}) end)
    end

    :ok
  end

  defp count(1, one, _many), do: "1 #{one}"
  defp count(number, _one, many), do: "#{number} #{many}"
end
