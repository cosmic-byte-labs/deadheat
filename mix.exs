defmodule Deadheat.MixProject do
  use Mix.Project

  @source_url "https://github.com/cosmic-byte-labs/deadheat"

  def project do
    [
      app: :deadheat,
      version: "0.1.0",
      description:
        "Parallel test lanes that finish together: CI machines pull ExUnit tests as they go",
      package: package(),
      source_url: @source_url,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      # The fixture project's test files belong to its own suite.
      test_load_filters: [&(String.ends_with?(&1, "_test.exs") and not fixture?(&1))],
      test_ignore_filters: [&fixture?/1],
      aliases: aliases(),
      dialyzer: dialyzer(),
      deps: deps()
    ]
  end

  # `quality` shares the test build, so it also checks test/support.
  def cli do
    [preferred_envs: [quality: :test, credo: :test, dialyzer: :test, "deps.audit": :test]]
  end

  def application do
    [
      extra_applications: [:logger, :public_key, :ssl]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp fixture?(path), do: String.starts_with?(path, "test/fixtures/")

  defp deps do
    [
      {:redix, "~> 1.5"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:styler, "~> 1.12", only: [:dev, :test], runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"},
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp dialyzer do
    [
      flags: [:extra_return, :missing_return],
      plt_add_apps: [:mix, :ex_unit],
      plt_core_path: "priv/plts",
      plt_local_path: "priv/plts"
    ]
  end

  defp aliases do
    [
      # Without the option Credo also reads the .credo.exs of parent directories,
      # and a worktree may lie inside another checkout.
      credo: ["credo --config-file .credo.exs"],
      # Compiling takes Hex off the code path, so its task goes first.
      quality: [
        "hex.audit",
        "format --check-formatted",
        "deps.unlock --check-unused",
        "compile --warnings-as-errors",
        "credo --strict",
        "dialyzer",
        "deps.audit"
      ]
    ]
  end
end
