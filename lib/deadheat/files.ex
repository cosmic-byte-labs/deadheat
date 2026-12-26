defmodule Deadheat.Files do
  @moduledoc """
  Finds the run's test files.

  The rules are those of `deadheat start`, so that a lane given the same
  patterns or file list finds the same files. A lane in static mode splits
  them, a lane in pull mode checks with `sha256/1` that start planned them.
  """

  @default "test/**/*_test.exs"

  # How many files a message names.
  @named 5

  @doc """
  Returns the files relative to the current directory, each once.

  They come from `patterns`, as `Path.wildcard/1` reads them, or from `list`,
  the name of a file with one path per line (`-` for standard input).

  With neither they come from the default pattern, `test/**/*_test.exs`. As
  `deadheat start` does not know the Mix project, that is an error when
  `mix test` would run other files. `project` is the project's configuration.
  """
  @spec collect([String.t()], String.t() | nil, keyword()) ::
          {:ok, [Path.t()]} | {:error, String.t()}
  def collect(patterns, list, project) do
    root = File.cwd!()

    result =
      case {patterns, list && String.trim(list)} do
        {[], none} when none in [nil, ""] -> default(project, root)
        {patterns, none} when none in [nil, ""] -> collect_each(patterns, &matching(&1, root))
        {[], list} -> from_list(list, root)
        _ -> {:error, "give either --files-from or patterns, not both"}
      end

    with {:ok, files} <- result, do: {:ok, Enum.uniq(files)}
  end

  @doc "Identifies a list of files as `files_sha256` in `docs/store.md` does."
  @spec sha256([Path.t()]) :: String.t()
  def sha256(files) do
    lines = files |> Enum.sort() |> Enum.map(&[&1, "\n"])
    Base.encode16(:crypto.hash(:sha256, lines), case: :lower)
  end

  defp default(project, root) do
    with {:ok, files} <- matching(@default, root) do
      expected = mix_test_files(project, root)

      case {expected -- files, files -- expected} do
        {[], []} -> {:ok, files}
        {left_out, extra} -> {:error, describe_difference(left_out, extra)}
      end
    end
  end

  # What `mix test` runs without arguments, see `do_run/3` in `Mix.Tasks.Test`,
  # which has no function for it. `:test_ignore_filters` play no part: they only
  # silence the warning about files that `:test_load_filters` do not match.
  # At the root of an umbrella project `mix test` runs the applications' tests only.
  defp mix_test_files(project, root) do
    case Mix.Project.apps_paths(project) do
      nil -> project_test_files(project, root)
      apps -> Enum.flat_map(apps, fn {app, path} -> app_test_files(app, path) end)
    end
  end

  defp app_test_files(app, path) do
    files =
      Mix.Project.in_project(app, path, fn _module ->
        project_test_files(Mix.Project.config(), File.cwd!())
      end)

    Enum.map(files, &Path.join(path, &1))
  end

  defp project_test_files(project, root) do
    pattern = project[:test_pattern] || "*.{ex,exs}"
    filters = project[:test_load_filters] || [&String.ends_with?(&1, "_test.exs")]

    (project[:test_paths] || ["test"])
    |> Enum.flat_map(&if File.dir?(&1), do: Path.wildcard("#{&1}/**/#{pattern}"), else: [&1])
    |> Enum.filter(&(File.regular?(&1) and matches_any?(filters, &1)))
    |> Enum.map(fn path ->
      case normalise(path, root) do
        {:ok, relative} -> relative
        # A test path outside the project.
        {:error, _} -> path
      end
    end)
    |> Enum.uniq()
  end

  defp matches_any?(filters, path), do: Enum.any?(filters, &match(&1, path))

  defp match(filter, path) when is_binary(filter), do: path == filter
  defp match(filter, path) when is_function(filter, 1), do: filter.(path)
  defp match(%Regex{} = filter, path), do: Regex.match?(filter, path)

  defp describe_difference(left_out, extra) do
    "the default pattern #{@default} does not find the test files that \"mix test\" runs " <>
      "in this project" <>
      name_files("only \"mix test\" runs", left_out) <>
      name_files("only the pattern finds", extra) <>
      ~s(\n  Give "deadheat start" and "mix deadheat.test" the same patterns or file list ) <>
      "(--files-from)."
  end

  defp name_files(_title, []), do: ""

  defp name_files(title, files) do
    {named, rest} = files |> Enum.sort() |> Enum.split(@named)
    more = if rest == [], do: [], else: ["and #{length(rest)} more"]
    Enum.join(["\n  #{title}:" | named ++ more], "\n    ")
  end

  defp matching(pattern, root) do
    case pattern |> Path.wildcard() |> Enum.filter(&File.regular?/1) do
      [] ->
        {:error,
         "no file matches the pattern #{inspect(pattern)} in #{root}\n  " <>
           "Is this the project's directory? Patterns are relative to the current directory."}

      files ->
        collect_each(files, &normalise(&1, root))
    end
  rescue
    # Unbalanced or nested braces, or an empty pattern.
    _ in [ErlangError, CaseClauseError, MatchError] ->
      {:error, "the pattern #{inspect(pattern)} is not valid"}
  end

  defp from_list(name, root) do
    with {:ok, content} <- read_list(name) do
      content = String.trim_leading(content, "\uFEFF")
      # `git ls-files -z` separates with NUL.
      separator = if String.contains?(content, "\0"), do: "\0", else: "\n"
      # Trimming also takes away the \r of a Windows line end.
      paths = content |> String.split(separator) |> Enum.map(&String.trim/1)

      case Enum.reject(paths, &(&1 == "")) do
        [] -> {:error, "the run has no test files: the file list is empty"}
        paths -> collect_each(paths, &listed(&1, root))
      end
    end
  end

  defp read_list(name) do
    content = if name == "-", do: IO.read(:stdio, :eof), else: File.read(name)

    case content do
      :eof -> {:ok, ""}
      {:ok, content} -> check_encoding(content)
      content when is_binary(content) -> check_encoding(content)
      {:error, reason} -> {:error, "cannot read the file list #{name}: #{describe(reason)}"}
    end
  end

  defp check_encoding(content) do
    if String.valid?(content), do: {:ok, content}, else: {:error, "the file list is not UTF-8"}
  end

  defp describe(reason) when is_atom(reason), do: to_string(:file.format_error(reason))
  defp describe(reason), do: inspect(reason)

  defp listed(path, root) do
    if File.regular?(path) do
      normalise(path, root)
    else
      {:error, "#{inspect(path)} in the file list is not a file in #{root}"}
    end
  end

  # Every lane hashes the paths, so one file must have one spelling.
  defp normalise(path, root) do
    full = Path.expand(path, root)

    case Path.relative_to(full, root) do
      ^full -> {:error, "#{inspect(path)} is not a file below #{root}"}
      relative -> {:ok, relative}
    end
  end

  # Stops at the first error.
  defp collect_each(items, fun) do
    items
    |> Enum.reduce_while([], fn item, files ->
      case fun.(item) do
        {:ok, found} -> {:cont, [found | files]}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:error, message} -> {:error, message}
      files -> {:ok, files |> Enum.reverse() |> List.flatten()}
    end
  end
end
