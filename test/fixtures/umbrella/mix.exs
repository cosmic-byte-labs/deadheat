defmodule Umbrella.MixProject do
  use Mix.Project

  # For the paths see the mix.exs of the project "suite".
  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      deps_path: "../../../deps",
      lockfile: "../../../mix.lock",
      deps: []
    ]
  end
end
