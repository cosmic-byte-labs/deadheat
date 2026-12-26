defmodule Deadheat.MixProject do
  use Mix.Project

  def project do
    [
      app: :deadheat,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      # The fixture project's test files belong to its own suite.
      test_load_filters: [&(String.ends_with?(&1, "_test.exs") and not fixture?(&1))],
      test_ignore_filters: [&fixture?/1],
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp fixture?(path), do: String.starts_with?(path, "test/fixtures/")

  defp deps do
    [
      {:redix, "~> 1.5"}
    ]
  end
end
