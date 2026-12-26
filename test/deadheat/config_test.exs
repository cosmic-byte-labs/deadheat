defmodule Deadheat.ConfigTest do
  use ExUnit.Case, async: true

  alias Deadheat.Config

  @static %{"DEADHEAT_MODE" => "static", "DEADHEAT_LANE" => "2", "DEADHEAT_LANES" => "3"}
  @pull Map.merge(%{@static | "DEADHEAT_MODE" => "pull"}, %{
          "DEADHEAT_RUN_KEY" => "api:123:1",
          "DEADHEAT_REDIS_URL" => "redis://localhost",
          "DEADHEAT_BRANCH" => "feature/x"
        })

  test "static mode needs only the lane numbers" do
    assert Config.from_env(@static) == {:ok, %Config{mode: :static, lane: 2, lanes: 3}}
  end

  test "pull mode reads the run and fills in the defaults" do
    assert {:ok, config} = Config.from_env(@pull)

    assert config == %Config{
             mode: :pull,
             lane: 2,
             lanes: 3,
             run_key: "api:123:1",
             redis_url: "redis://localhost",
             suite: "default",
             branch: "feature/x",
             trusted?: false
           }
  end

  test "drops the white space around values and then skips the empty ones" do
    env = for {name, value} <- @pull, into: %{}, do: {name, " #{value}\r\n"}
    env = Map.put(env, "DEADHEAT_SUITE", " \n")
    assert Config.from_env(env) == Config.from_env(@pull)
  end

  test "only the trusted branch is trusted, and never a pull request" do
    for {changes, trusted?} <- [
          {%{"DEADHEAT_BRANCH" => "main"}, true},
          {%{"DEADHEAT_BRANCH" => "main", "GITHUB_HEAD_REF" => " "}, true},
          {%{"DEADHEAT_BRANCH" => "main", "GITHUB_HEAD_REF" => "main"}, false},
          {%{"DEADHEAT_BRANCH" => "", "GITHUB_HEAD_REF" => "main"}, false},
          {%{"DEADHEAT_TRUSTED_BRANCH" => "trunk", "DEADHEAT_BRANCH" => "trunk"}, true},
          {%{"DEADHEAT_TRUSTED_BRANCH" => "trunk", "DEADHEAT_BRANCH" => "main"}, false}
        ] do
      assert {:ok, %{trusted?: ^trusted?}} = Config.from_env(Map.merge(@pull, changes))
    end
  end

  test "debugging is on when its variable is not empty" do
    for {value, debug?} <- [{"1", true}, {"", false}, {" ", false}] do
      env = Map.put(@pull, "DEADHEAT_DEBUG", value)
      assert {:ok, %{debug?: ^debug?}} = Config.from_env(env)
    end
  end

  test "does not show the store's URL when printed" do
    {:ok, config} = Config.from_env(%{@pull | "DEADHEAT_REDIS_URL" => "redis://me:secret@h"})
    refute inspect(config) =~ "secret"
  end

  test "the branch falls back to GitHub's variables, skipping empty ones" do
    github = %{"DEADHEAT_BRANCH" => "", "GITHUB_HEAD_REF" => "", "GITHUB_REF_NAME" => "main"}
    assert {:ok, %{branch: "main"}} = Config.from_env(Map.merge(@pull, github))

    github = %{github | "GITHUB_HEAD_REF" => "topic"}
    assert {:ok, %{branch: "topic"}} = Config.from_env(Map.merge(@pull, github))
  end

  test "names the variable that is missing or wrong" do
    for {changes, message} <- [
          {%{"DEADHEAT_MODE" => ""}, "DEADHEAT_MODE must be set"},
          {%{"DEADHEAT_MODE" => "push"}, "DEADHEAT_MODE must be pull or static"},
          {%{"DEADHEAT_LANES" => "x"}, "DEADHEAT_LANES must be a positive integer"},
          {%{"DEADHEAT_LANE" => "0"}, "DEADHEAT_LANE must be a positive integer"},
          {%{"DEADHEAT_LANE" => "4"}, "DEADHEAT_LANE must be between 1 and DEADHEAT_LANES (3)"},
          {%{"DEADHEAT_RUN_KEY" => ""}, "DEADHEAT_RUN_KEY must be set"},
          {%{"DEADHEAT_RUN_KEY" => "123:1"}, "DEADHEAT_RUN_KEY is malformed"},
          {%{"DEADHEAT_SUITE" => "a b"}, "DEADHEAT_SUITE is malformed"},
          {%{"DEADHEAT_REDIS_URL" => ""}, "DEADHEAT_REDIS_URL must be set"},
          {%{"DEADHEAT_BRANCH" => ""}, "DEADHEAT_BRANCH or GITHUB_HEAD_REF"}
        ] do
      assert {:error, error} = Config.from_env(Map.merge(@pull, changes))
      assert error =~ message
    end
  end
end
