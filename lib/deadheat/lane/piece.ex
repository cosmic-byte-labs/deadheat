defmodule Deadheat.Lane.Piece do
  @moduledoc """
  Loads a long sync file so that this lane runs only its part of the tests.

  The plan deals the tests of such a file to several lanes, by name. One of the
  pieces is the owner's: its lane also runs every test that the plan does not name,
  as one that was added or renamed since. So each test runs in exactly one lane.

  ExUnit's own filters cannot do this. They are fixed when the suite starts, before
  any file is compiled, and one filter holds for all files. A name is not unique in
  a suite. A `:location` can hit the last test of the module above, and does not tell
  the tests of a loop apart. And `--include` brings an excluded test back.

  Instead the tests of other lanes are taken out of the module as it compiles. ExUnit
  collects tests in a module attribute, which a hook of `ExUnit.Case` reads at the end
  of the module. A compiler tracer sees that hook coming and removes them just before.
  ExUnit never hears of them: they are not in its counts, not even as excluded, and
  `setup_all` does not run in a module without a test left.

  Tracers are public, but the name of the attribute is not. So each loaded module is
  asked for its tests, and the lane fails if any belongs to another lane.
  """

  alias Deadheat.Lane.Loader
  alias Deadheat.Lane.Progress
  alias Deadheat.Store

  @typedoc """
  A piece of this lane. `rest` holds the tests that the other lanes have of the file
  when this lane is the owner, else it is `nil`.
  """
  @type t :: %{
          file: Path.t(),
          tests: MapSet.t(String.t()),
          rest: MapSet.t(String.t()) | nil
        }

  @doc "The name of a test in the plan and in the history, unique in its file."
  @spec test_name(module(), atom()) :: String.t()
  def test_name(module, test), do: "#{inspect(module)} #{test}"

  @doc "The pieces of a lane, given the shares of all lanes."
  @spec of_lane([Store.share()], Store.lane()) :: [t()]
  def of_lane(shares, lane) do
    {%{pieces: own}, others} = List.pop_at(shares, lane - 1)

    for %{file: file, tests: tests, owner?: owner?} <- own do
      rest = for %{pieces: pieces} <- others, %{file: ^file} = piece <- pieces, do: piece.tests

      %{
        file: file,
        tests: MapSet.new(tests),
        rest: if(owner?, do: rest |> Enum.concat() |> MapSet.new())
      }
    end
  end

  @doc "Loads the files of the pieces one by one. Answers as `Deadheat.Lane.Loader.load/2`."
  @spec load([t()], Path.t()) ::
          {:ok, [Progress.loaded_file()], warned? :: boolean()}
          | {:error, {:missing_files, [Path.t()]} | {:not_split, module()}}
          | :error
  def load(pieces, root) do
    Enum.reduce_while(pieces, {:ok, [], false}, fn piece, {:ok, files, warned?} ->
      with {:ok, [{_path, modules}] = file, warns?} <- load_traced(piece, root),
           nil <- Enum.find(Map.keys(modules), &foreign_test?(&1, piece)) do
        {:cont, {:ok, files ++ file, warned? or warns?}}
      else
        module when is_atom(module) and module != :error ->
          {:halt, {:error, {:not_split, module}}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp load_traced(piece, root) do
    tracers = Code.get_compiler_option(:tracers)
    :persistent_term.put(__MODULE__, piece)
    Code.put_compiler_option(:tracers, tracers ++ [__MODULE__])

    try do
      Loader.load([piece.file], root)
    after
      Code.put_compiler_option(:tracers, tracers)
      :persistent_term.erase(__MODULE__)
    end
  end

  defp foreign_test?(module, piece) do
    not Enum.all?(module.__ex_unit__().tests, &runs?(piece, module, &1.name))
  end

  defp runs?(%{tests: tests, rest: nil}, module, test), do: test_name(module, test) in tests
  defp runs?(%{rest: rest}, module, test), do: test_name(module, test) not in rest

  @doc false
  def trace({:remote_macro, _meta, ExUnit.Case, :__before_compile__, 1}, env) do
    piece = :persistent_term.get(__MODULE__)
    module = env.module

    # A test that runs meanwhile may compile a test module of its own. Only the
    # modules of the piece's file lose tests. The attribute accumulates, with the
    # last test first.
    if String.ends_with?(env.file, "/" <> piece.file) do
      tests = module |> Module.delete_attribute(:ex_unit_tests) |> List.wrap() |> Enum.reverse()

      for test <- tests,
          runs?(piece, module, test.name),
          do: Module.put_attribute(module, :ex_unit_tests, test)
    end

    :ok
  end

  def trace(_event, _env), do: :ok
end
