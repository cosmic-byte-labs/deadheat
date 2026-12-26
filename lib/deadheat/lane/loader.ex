defmodule Deadheat.Lane.Loader do
  @moduledoc """
  Loads test files into the running suite and tells which file defined what.

  Files are required in parallel. The compiler reports each module together
  with the file it was requiring at the time, so a module is credited to the
  right file even when a macro or a nested `Code.require_file/1` defined it.

  A module's kind comes from `module.__ex_unit__(:config)`, which
  `ExUnit.Case` generates and `ExUnit.Server` reads. It is not a public API.
  """

  alias Deadheat.Lane.Progress

  @doc """
  Requires `paths`, which are relative to `root`.

  Answers what each file defined and whether the compiler warned about any.
  Returns `:error` when a file does not compile; the compiler has printed why.
  Loads nothing when a file is missing.
  """
  @spec load([Path.t()], Path.t()) ::
          {:ok, [Progress.loaded_file()], warned? :: boolean()}
          | {:error, {:missing_files, [Path.t()]}}
          | :error
  def load([], _root), do: {:ok, [], false}

  def load(paths, root) do
    case Enum.reject(paths, &(&1 |> Path.expand(root) |> File.regular?())) do
      [] -> require_files(paths, root)
      missing -> {:error, {:missing_files, missing}}
    end
  end

  defp require_files(paths, root) do
    absolute = Enum.map(paths, &Path.expand(&1, root))
    owner = self()
    ref = make_ref()

    # Called in this process, but it has no other way to return the file.
    each_module = fn file, module, _binary -> send(owner, {ref, file, module}) end

    result =
      Kernel.ParallelCompiler.require(absolute,
        each_module: each_module,
        return_diagnostics: true
      )

    defined = collect(ref, %{})

    case result do
      {:ok, _modules, info} ->
        files =
          Enum.zip_with(paths, absolute, fn path, file ->
            {path, test_modules(Map.get(defined, file, []))}
          end)

        {:ok, files, info.compile_warnings != [] or info.runtime_warnings != []}

      {:error, _errors, _info} ->
        :error
    end
  end

  defp collect(ref, defined) do
    receive do
      {^ref, file, module} ->
        collect(ref, Map.update(defined, file, [module], &[module | &1]))
    after
      0 -> defined
    end
  end

  defp test_modules(modules) do
    for module <- modules,
        Code.ensure_loaded?(module),
        function_exported?(module, :__ex_unit__, 1),
        into: %{},
        do: {module, kind(module.__ex_unit__(:config))}
  end

  defp kind(%{async?: false}), do: :sync
  defp kind(%{group: nil}), do: :async
  defp kind(_), do: :grouped
end
