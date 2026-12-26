defmodule Deadheat.Config do
  @moduledoc """
  The settings of one lane, read from environment variables.

  | Variable | Needed |
  | --- | --- |
  | `DEADHEAT_MODE` | always: `pull` or `static` |
  | `DEADHEAT_LANE`, `DEADHEAT_LANES` | always |
  | `DEADHEAT_RUN_KEY`, `DEADHEAT_REDIS_URL` | in pull mode |
  | `DEADHEAT_BRANCH`, then `GITHUB_HEAD_REF`, then `GITHUB_REF_NAME` | in pull mode |
  | `DEADHEAT_SUITE` | no, default `default` |
  | `DEADHEAT_TRUSTED_BRANCH` | no, default `main` |
  | `DEADHEAT_DEBUG` | no. When set, a lane in pull mode prints each claim |

  Surrounding white space is dropped, as secrets often end in a newline. An
  empty variable then counts as unset: GitHub sets `GITHUB_HEAD_REF` to an empty
  string outside pull requests.

  `trusted?` tells whether the lane writes the suite's durations. That takes the
  trusted branch and no `GITHUB_HEAD_REF`: the head branch of a pull request may
  have the trusted branch's name.
  """

  # The URL may hold a password, and crash reports print this struct.
  @derive {Inspect, except: [:redis_url]}
  @enforce_keys [:mode, :lane, :lanes]
  defstruct [
    :mode,
    :lane,
    :lanes,
    :run_key,
    :redis_url,
    :suite,
    :branch,
    trusted?: false,
    debug?: false
  ]

  @typedoc "In static mode only `mode`, `lane` and `lanes` are set."
  @type t :: %__MODULE__{
          mode: :pull | :static,
          lane: pos_integer(),
          lanes: pos_integer(),
          run_key: String.t() | nil,
          redis_url: String.t() | nil,
          suite: String.t() | nil,
          branch: String.t() | nil,
          trusted?: boolean(),
          debug?: boolean()
        }

  @name "[A-Za-z0-9_.-]+"

  @doc "Reads the settings from `env`, a map such as `System.get_env/0` returns."
  @spec from_env(%{optional(String.t()) => String.t()}) :: {:ok, t()} | {:error, String.t()}
  def from_env(env) do
    with {:ok, mode} <- mode(env),
         {:ok, lanes} <- positive_integer(env, "DEADHEAT_LANES"),
         {:ok, lane} <- positive_integer(env, "DEADHEAT_LANE"),
         :ok <- check_lane(lane, lanes) do
      pull_settings(%__MODULE__{mode: mode, lane: lane, lanes: lanes}, env)
    end
  end

  defp pull_settings(%{mode: :static} = config, _env), do: {:ok, config}

  defp pull_settings(%{mode: :pull} = config, env) do
    suite = get(env, "DEADHEAT_SUITE") || "default"
    trusted_branch = get(env, "DEADHEAT_TRUSTED_BRANCH") || "main"

    with {:ok, run_key} <- fetch(env, ["DEADHEAT_RUN_KEY"]),
         :ok <- check_format("DEADHEAT_RUN_KEY", run_key, "#{@name}:#{@name}:#{@name}"),
         :ok <- check_format("DEADHEAT_SUITE", suite, @name),
         {:ok, redis_url} <- fetch(env, ["DEADHEAT_REDIS_URL"]),
         {:ok, branch} <- fetch(env, ["DEADHEAT_BRANCH", "GITHUB_HEAD_REF", "GITHUB_REF_NAME"]) do
      {:ok,
       %{
         config
         | run_key: run_key,
           redis_url: redis_url,
           suite: suite,
           branch: branch,
           trusted?: branch == trusted_branch and get(env, "GITHUB_HEAD_REF") == nil,
           debug?: get(env, "DEADHEAT_DEBUG") != nil
       }}
    end
  end

  defp mode(env) do
    case fetch(env, ["DEADHEAT_MODE"]) do
      {:ok, "pull"} -> {:ok, :pull}
      {:ok, "static"} -> {:ok, :static}
      {:ok, other} -> {:error, "DEADHEAT_MODE must be pull or static, got: #{inspect(other)}"}
      {:error, message} -> {:error, message}
    end
  end

  defp positive_integer(env, name) do
    with {:ok, value} <- fetch(env, [name]) do
      case Integer.parse(value) do
        {integer, ""} when integer > 0 -> {:ok, integer}
        _ -> {:error, "#{name} must be a positive integer, got: #{inspect(value)}"}
      end
    end
  end

  defp check_lane(lane, lanes) when lane <= lanes, do: :ok

  defp check_lane(lane, lanes),
    do: {:error, "DEADHEAT_LANE must be between 1 and DEADHEAT_LANES (#{lanes}), got: #{lane}"}

  defp check_format(name, value, pattern) do
    if value =~ Regex.compile!("\\A#{pattern}\\z") do
      :ok
    else
      {:error, "#{name} is malformed: #{inspect(value)}"}
    end
  end

  defp fetch(env, names) do
    case Enum.find_value(names, &get(env, &1)) do
      nil -> {:error, "#{Enum.join(names, " or ")} must be set"}
      value -> {:ok, value}
    end
  end

  defp get(env, name) do
    case env |> Map.get(name, "") |> String.trim() do
      "" -> nil
      value -> value
    end
  end
end
