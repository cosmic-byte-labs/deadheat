defmodule Deadheat.FilesTest do
  # Changes the working directory.
  use ExUnit.Case, async: false

  alias Deadheat.Files

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    for path <- ~w(test/a_test.exs test/sub/b_test.exs test/sub/c.exs lib/d_test.exs) do
      File.mkdir_p!(Path.join(root, Path.dirname(path)))
      File.touch!(Path.join(root, path))
    end

    File.mkdir_p!(Path.join(root, "test/dir_test.exs"))
    previous = File.cwd!()
    File.cd!(root)
    on_exit(fn -> File.cd!(previous) end)
  end

  test "finds the *_test.exs files below test by default" do
    for list <- [nil, "", " "] do
      assert Files.collect([], list, []) == {:ok, ["test/a_test.exs", "test/sub/b_test.exs"]}
    end
  end

  test "patterns replace the default, and each file is there once", %{tmp_dir: root} do
    patterns = ["lib/*_test.exs", "./test/{a,b}_test.exs", "test/sub/../a_*", root <> "/lib/*"]
    assert Files.collect(patterns, nil, []) == {:ok, ["lib/d_test.exs", "test/a_test.exs"]}
  end

  test "a pattern that matches no file is an error", %{tmp_dir: root} do
    for pattern <- ["spec/*_test.exs", "test/dir_test.exs", "["] do
      assert {:error, message} = Files.collect(["lib/*", pattern], nil, [])
      assert message =~ "no file matches the pattern #{inspect(pattern)} in #{root}"
    end
  end

  test "a pattern that cannot be read is an error" do
    for pattern <- ["{a,b", "test/{a,{b,c}}_test.exs", ""] do
      assert Files.collect([pattern], nil, []) ==
               {:error, "the pattern #{inspect(pattern)} is not valid"}
    end
  end

  test "reads a list of files", %{tmp_dir: root} do
    expected = {:ok, ["test/sub/c.exs", "lib/d_test.exs"]}

    for content <- [
          "test/sub/c.exs\nlib/d_test.exs\n",
          "\uFEFF test/sub/c.exs \r\n\r\nlib/d_test.exs\r\ntest/sub/c.exs",
          "test/sub/c.exs\0lib/d_test.exs\0",
          "./test//sub/c.exs\n#{root}/lib/d_test.exs"
        ] do
      File.write!("list", content)
      assert Files.collect([], "list", []) == expected
    end
  end

  test "names what is wrong with a list", %{tmp_dir: root} do
    for {content, message} <- [
          {"lib/d_test.exs\ntest/x_test.exs", ~s("test/x_test.exs" in the file list is not a)},
          {"test/sub", ~s("test/sub" in the file list is not a file in #{root})},
          {"/etc/passwd", ~s("/etc/passwd" is not a file below #{root})},
          {" \n\r\n", "the run has no test files"},
          {<<"test/\xFF_test.exs">>, "not UTF-8"}
        ] do
      File.write!("list", content)
      assert {:error, error} = Files.collect([], "list", [])
      assert error =~ message
    end

    assert Files.collect([], "none", []) ==
             {:error, "cannot read the file list none: no such file or directory"}

    assert {:error, "give either" <> _} = Files.collect(["test/*"], "list", [])
  end

  test "identifies files as deadheat start does" do
    # From sha256sum, as in docs/store.md. The order is that of the bytes.
    files =
      ~w(test/a_test.exs test/é_test.exs test/a/b_test.exs test/B_test.exs test/a-b_test.exs)

    assert Files.sha256(files) ==
             "149bd85fdd3aadaa39bc225e889a8c3b00f80cc4b6fcccf3c45824a39e0cc879"
  end

  describe "the default pattern and the files of mix test" do
    @default_files {:ok, ["test/a_test.exs", "test/sub/b_test.exs"]}

    test "agree" do
      for project <- [
            [test_paths: ["test"], test_pattern: "*_test.exs"],
            [test_paths: ["./test/", "none"]],
            [test_paths: ["test/a_test.exs", "test/sub"]],
            [test_load_filters: ["test/a_test.exs", ~r"/sub/.*_test"]],
            # Load filters go first, and files that neither match only cause a warning.
            [test_ignore_filters: ["test/a_test.exs", ~r/./, fn _ -> true end]]
          ] do
        assert Files.collect([], nil, project) == @default_files
      end
    end

    test "do not agree" do
      for {project, left_out, extra} <- [
            {[test_paths: ["test", "lib"]], ["lib/d_test.exs"], []},
            {[test_paths: ["test/sub"]], [], ["test/a_test.exs"]},
            {[test_pattern: "a*"], [], ["test/sub/b_test.exs"]},
            {[test_load_filters: [&(not String.ends_with?(&1, "a_test.exs"))]],
             ["test/sub/c.exs"], ["test/a_test.exs"]},
            {[test_load_filters: []], [], ["test/a_test.exs", "test/sub/b_test.exs"]}
          ] do
        assert {:error, message} = Files.collect([], " ", project)
        assert message =~ ~s("deadheat start" and "mix deadheat.test" the same patterns or file)
        assert named(message, "only \"mix test\" runs") == left_out
        assert named(message, "only the pattern finds") == extra
      end
    end

    test "do not agree on many files" do
      for number <- 1..7, do: File.touch!("lib/#{number}_test.exs")
      assert {:error, message} = Files.collect([], nil, test_paths: ["test", "lib"])

      assert named(message, "only \"mix test\" runs") ==
               for(number <- 1..5, do: "lib/#{number}_test.exs") ++ ["and 3 more"]
    end

    test "do not agree at the root of an umbrella project" do
      File.mkdir_p!("apps/one/spec")
      File.touch!("apps/one/spec/e_test.exs")

      File.write!("apps/one/mix.exs", """
      defmodule Deadheat.FilesTest.One.MixProject do
        use Mix.Project
        def project, do: [app: :one, version: "0.1.0", test_paths: ["spec"]]
      end
      """)

      assert {:error, message} = Files.collect([], nil, apps_path: "apps")
      assert named(message, "only \"mix test\" runs") == ["apps/one/spec/e_test.exs"]

      assert named(message, "only the pattern finds") == [
               "test/a_test.exs",
               "test/sub/b_test.exs"
             ]
    end

    test "are not compared when patterns or a list are given" do
      project = [test_paths: ["lib"]]
      File.write!("list", "test/a_test.exs")
      assert Files.collect(["test/a*"], nil, project) == {:ok, ["test/a_test.exs"]}
      assert Files.collect([], "list", project) == {:ok, ["test/a_test.exs"]}
    end

    # The indented lines below `title` in the message.
    defp named(message, title) do
      message
      |> String.split("\n")
      |> Enum.drop_while(&(&1 != "  #{title}:"))
      |> Enum.drop(1)
      |> Enum.take_while(&String.starts_with?(&1, "    "))
      |> Enum.map(&String.trim/1)
    end
  end
end
