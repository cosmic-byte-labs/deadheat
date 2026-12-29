# Changelog

## 0.1.0 (unreleased)

The first release. Deadheat works with Elixir and ExUnit.

- `deadheat start` plans a test run once and writes the plan to a Redis or
  Valkey server. Test files that can run alongside others go into one queue of
  batches that shrink towards the end. Files with `async: false` are dealt out
  as one share per lane.
- `mix deadheat.test` runs one lane. It claims the next batch whenever a core is
  free, so a slow or late machine runs fewer tests and a fast one runs more.
- `deadheat check` fails the run, and names the files, if a lane died, a batch
  was never claimed or a test failed.
- The test files that failed in the last run on the branch run first.
- The lanes record how long each test file takes, per branch, for the next run.
- A file with `async: false` that takes longer than a whole lane is split by
  test over the lanes. `--split-tests off` turns this off.
- A lane that is run again repeats only what did not pass.
- When the store cannot be reached at the start, the run falls back to a fixed
  split and the tests still decide the result.
- The store can be reached over TLS with `rediss://` and `valkeys://` URLs.
- The `deadheat` program is built for Linux on x86-64 and arm64.
