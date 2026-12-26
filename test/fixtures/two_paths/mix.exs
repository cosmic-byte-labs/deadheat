defmodule TwoPaths.MixProject do
  use Mix.Project

  # A second test path, which the default pattern of deadheat does not cover.
  # For the rest see the mix.exs of the project next to this one.
  def project do
    [
      app: :two_paths,
      version: "0.1.0",
      test_paths: ["test", "integration"],
      deps_path: "../../../deps",
      lockfile: "../../../mix.lock",
      deps: [{:deadheat, path: "../../.."}]
    ]
  end
end
