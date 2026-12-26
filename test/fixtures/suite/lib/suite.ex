defmodule Suite do
  @moduledoc "Lets the fixture tests leave proof that they ran."

  @doc "Appends a line to the file named by `SUITE_LOG`."
  def ran(name) do
    File.write!(System.fetch_env!("SUITE_LOG"), "#{inspect(name)}\n", [:append])
  end

  @doc "Whether the tests meant to fail should do so."
  def fail?, do: System.get_env("SUITE_FAIL") == "1"
end
