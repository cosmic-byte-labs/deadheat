# Credo's default checks. Anything not set here comes from its own configuration.
%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{
        included: ["lib/", "test/", "mix.exs"],
        # The fixture projects are test data.
        excluded: ["test/fixtures/"]
      }
    }
  ]
}
