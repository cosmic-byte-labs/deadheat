# Used by "mix format"
[
  plugins: [Styler],
  # The default of "mix format"; Styler's is wider.
  line_length: 98,
  inputs: ["{mix,.formatter,.credo}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  # The fixture projects are test data.
  excludes: ["test/fixtures/**"]
]
