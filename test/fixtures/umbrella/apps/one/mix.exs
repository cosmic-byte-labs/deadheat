defmodule One.MixProject do
  use Mix.Project

  def project do
    [
      app: :one,
      version: "0.1.0",
      deps_path: "../../../../../deps",
      lockfile: "../../../../../mix.lock",
      deps: [{:deadheat, path: "../../../../.."}]
    ]
  end
end
