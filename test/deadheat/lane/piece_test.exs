defmodule Deadheat.Lane.PieceTest do
  # Not async, as it sets the compiler's tracers.
  use ExUnit.Case, async: false

  alias Deadheat.Lane.Piece

  @moduletag :tmp_dir

  # Unregistered, so that the suite that runs this does not run them.
  @source ~S"""
  defmodule PieceFixture.OneTest do
    use ExUnit.Case, register: false, parameterize: [%{p: 1}, %{p: 2}]

    test "a", %{p: _}, do: :ok

    describe "loop" do
      for i <- 1..3, do: test("#{i}", do: :ok)
    end
  end

  defmodule PieceFixture.TwoTest do
    use ExUnit.Case, register: false

    test "a", do: :ok
    test "new", do: :ok
  end
  """

  # Lane 1 has tests of both modules. The plan does not know TwoTest's "new".
  @one ["PieceFixture.OneTest test a", "PieceFixture.OneTest test loop 2"]
  @two ["PieceFixture.OneTest test loop 1", "PieceFixture.TwoTest test deleted"]
  @three ["PieceFixture.OneTest test loop 3", "PieceFixture.TwoTest test a"]

  test "every test is left in the module on one lane, a new one on the owner's", context do
    File.write!(Path.join(context.tmp_dir, "a.exs"), @source)
    tracers = Code.get_compiler_option(:tracers)

    assert load(context, 1) == [
             {PieceFixture.OneTest, :"test a"},
             {PieceFixture.OneTest, :"test loop 2"}
           ]

    assert load(context, 2) == [
             {PieceFixture.OneTest, :"test loop 1"},
             {PieceFixture.TwoTest, :"test new"}
           ]

    assert load(context, 3) == [
             {PieceFixture.OneTest, :"test loop 3"},
             {PieceFixture.TwoTest, :"test a"}
           ]

    assert Code.get_compiler_option(:tracers) == tracers
  end

  test "a module that keeps a test of another lane is an error", context do
    # As if ExUnit no longer collected tests where the tracer looks for them.
    File.write!(Path.join(context.tmp_dir, "a.exs"), """
    defmodule PieceFixture.OneTest do
      def __ex_unit__, do: %ExUnit.TestModule{tests: [%ExUnit.Test{name: :"test a"}]}
      def __ex_unit__(:config), do: %{async?: false, group: nil}
    end
    """)

    for {lane, expected} <- [
          {1, {:ok, [{"a.exs", %{PieceFixture.OneTest => :sync}}], false}},
          {2, {:error, {:not_split, PieceFixture.OneTest}}},
          {3, {:error, {:not_split, PieceFixture.OneTest}}}
        ] do
      assert Piece.load(pieces(lane), context.tmp_dir) == expected
      purge(context)
    end
  end

  test "a file that is missing is an error", context do
    assert Piece.load(pieces(1), context.tmp_dir) == {:error, {:missing_files, ["a.exs"]}}
  end

  # The tests that ExUnit would run.
  defp load(context, lane) do
    assert {:ok, [{"a.exs", modules}], false} = Piece.load(pieces(lane), context.tmp_dir)

    tests =
      for {module, _} <- modules, test <- module.__ex_unit__().tests, do: {module, test.name}

    purge(context)
    Enum.sort(tests)
  end

  defp pieces(lane) do
    shares =
      for {tests, owner?} <- [{@one, false}, {@two, true}, {@three, false}],
          do: %{
            files: [],
            pieces: [%{file: "a.exs", tests: tests, owner?: owner?}],
            predicted_ms: 0
          }

    Piece.of_lane(shares, lane)
  end

  defp purge(context) do
    Code.unrequire_files([Path.join(context.tmp_dir, "a.exs")])

    for module <- [PieceFixture.OneTest, PieceFixture.TwoTest] do
      :code.delete(module)
      :code.purge(module)
    end
  end
end
