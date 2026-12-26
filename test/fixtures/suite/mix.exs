defmodule Suite.MixProject do
  use Mix.Project

  # Shares the dependencies and lock file of deadheat itself, so it needs no
  # "mix deps.get". The integration tests set MIX_BUILD_PATH.
  def project do
    [
      app: :suite,
      version: "0.1.0",
      deps_path: "../../../deps",
      lockfile: "../../../mix.lock",
      deps: [{:deadheat, path: "../../.."}]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
