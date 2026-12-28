<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-dark.svg">
    <img src="docs/images/logo.svg" width="72" height="72" alt="Deadheat logo: four lanes that start apart, speed up and reach the finish line together">
  </picture>
</p>

# Deadheat

**Parallel test lanes that finish together.**

When CI runs your tests in parallel, the run is only as fast as its slowest machine. Split the test suite up front, and one slow or late runner keeps everyone waiting for test results while the others sit idle. Deadheat doesn't split up front. It plans the test suite once, then lets each machine pull its next batch of tests the moment it has a core free. Slow machines run fewer tests, fast machines run more, and the lanes cross the line together. A
final check fails the run if any planned test file didn't run.

Elixir and ExUnit · one Redis or Valkey · no service to run

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/slow-machine-dark.svg">
  <img src="docs/images/slow-machine.svg" alt="Example: with one slow machine a fixed split ends after 475 seconds and Deadheat after 367">
</picture>

*Example: four lanes, one of them on a slower machine. A fixed split hands it a
quarter of the tests regardless, so three machines sit idle while the run waits
on the fourth. With Deadheat the slow machine runs fewer tests, the others absorb the
difference, and all four finish close together.*

## Where it pays off

Splitting the tests up front is a bet that every machine is equally fast and starts on time.
On shared CI hardware that bet often loses, and a single lagging lane sets the
pace for the whole run. How much time that costs depends on your test suite and your
provider. The figures below are illustrations, not benchmarks.

### When one machine is slow

A noisy neighbour, a throttled CPU, a cold disk cache: it only takes one. That
is the figure above. The slow lane takes on fewer tests, and the run stops waiting for
it.

### When your provider mixes machine types

Some CI providers hand out whichever machine is free: the same core count, but a
newer or older CPU, a faster or slower disk. A fixed split can't know which lane
will land where. Deadheat doesn't need to.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/faster-machine-dark.svg">
  <img src="docs/images/faster-machine.svg" alt="Example: with one faster machine a fixed split still ends after 342 seconds and Deadheat after 318">
</picture>

*Example: one lane lands on a newer machine with the same core count. Under a
fixed split it finishes its quarter of the tests early and the extra speed goes unused. With
Deadheat it frees its cores sooner, claims more tests, and shortens the whole
run.*

### When a lane starts late

Runners rarely come up at the same moment. One waits in a queue, another takes
longer to restore its cache.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/late-lane-dark.svg">
  <img src="docs/images/late-lane.svg" alt="Example: with one lane starting 60 seconds late a fixed split ends after 405 seconds and Deadheat after 375">
</picture>

*Example: one machine starts a minute late. Under a fixed split, the run ends a
minute late. With Deadheat the other lanes work through the queue of tests in the meantime, leaving less for the latecomer.*

### When you're fixing a red build

After a failed run, the next push is usually the fix, and you want to know
whether it worked now, not after most of the test suite has run. Deadheat moves the test files that failed to the front of the next plan on that branch. This applies to
files that run alongside others; a file with `async: false` keeps its place in
its lane's share.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/failed-first-dark.svg">
  <img src="docs/images/failed-first.svg" alt="Example: a failing test is reported after 247 seconds in the first run and after 49 seconds in the next">
</picture>

*Example: the failing test sits in the middle of the test suite. On the next push its
file runs first, so the verdict arrives shortly after the tests start instead of
minutes in.*

### Also included

- **No timing file to maintain.** Lanes record how long each test file takes and keep
  them in the store, per branch. A branch with new or slower tests is planned on
  its own numbers.
- **Proof that everything ran.** `deadheat check` fails the run, and names the
  files, if a lane died, a batch was never claimed or a test failed. It covers
  every file that `deadheat start` planned.
- **Re-run just the failed job.** A flaky test turned one lane red? Re-run that
  job. It re-runs only the batches of tests that didn't pass, and the check goes green when
  it does.
- **No hard dependency on the store.** If the store is unreachable when the run
  starts, Deadheat falls back to a fixed split and your tests still decide the
  result. The check then reports that nothing was verified.

### When you won't see a difference

If your machines are identical, start on time, and your timings are well
maintained, a fixed split is already close to optimal, and Deadheat will take
about the same time. It earns its keep when a run doesn't go to plan.

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/how-it-works-dark.svg">
  <img src="docs/images/how-it-works.svg" alt="The start step writes a plan to the store, lanes claim batches from it and write results back, and the check step reads the store">
</picture>

*The plan is made once and kept in the store. Lanes only take from it. Nothing
is pushed to a lane, and no lane talks to another.*

1. **Plan once.** `deadheat start` runs in a job before the lanes, such as the
   build job. It lists the test files, weighs them with the durations of earlier
   runs and writes the plan to the store.
2. **Batches shrink.** Files that can run alongside others are cut into a queue
   of batches. The first are large and the last are tiny, so the lanes end close
   together.
3. **Lanes pull.** Each lane runs one ordinary ExUnit suite. It claims the next
   batch when every module it has loaded has started and a core is free. A
   faster lane claims more often.
4. **Run-alone files are dealt out.** Files with `async: false` and async groups
   cannot be pulled into a running suite, so every lane gets a share of them up
   front. A lane with a heavier share stops claiming batches earlier.
5. **Check.** A last job runs `deadheat check`. The lanes record durations for
   the next run.

A file with `async: false` that takes longer than a whole lane is split by test
over the lanes, so it cannot become the floor of the run time. The store layout
and every rule are written down in [docs/store.md](docs/store.md). How a lane
drives ExUnit, and the limits of splitting a file, are in
[docs/exunit.md](docs/exunit.md).

## Quick start

You need Elixir 1.20 or later, one Redis 5 or Valkey that the CI jobs can reach,
and the `deadheat` program. It is a single file with nothing to install beside
it: download it from the
[releases page](https://github.com/cosmic-byte-labs/deadheat/releases) in your
CI job.

Add the library to the test dependencies:

```elixir
{:deadheat, "~> 0.1", only: :test}
```

Then change the CI workflow in three places:

1. **Before the tests**, for example in the build job, run `deadheat start`
   once. It makes the plan.
2. **In each test job**, run `mix deadheat.test` instead of `mix test`.
3. **After the tests**, run `deadheat check` once. It fails the run if a test
   file did not run.

In GitHub Actions that looks like this, with the checkout, setup and build steps
left out. The run ID, the attempt and the branch are read from GitHub's own
variables.

```yaml
env:
  DEADHEAT_REDIS_URL: ${{ secrets.DEADHEAT_REDIS_URL }}
  DEADHEAT_LANES: 4

jobs:
  build:
    outputs:
      mode: ${{ steps.plan.outputs.mode }}
      run_key: ${{ steps.plan.outputs.run_key }}
    steps:
      - id: plan
        run: deadheat start

  test:
    needs: build
    strategy:
      fail-fast: false
      matrix:
        lane: [1, 2, 3, 4]
    env:
      MIX_ENV: test
      DEADHEAT_MODE: ${{ needs.build.outputs.mode }}
      DEADHEAT_RUN_KEY: ${{ needs.build.outputs.run_key }}
      DEADHEAT_LANE: ${{ matrix.lane }}
    steps:
      - run: mix deadheat.test

  check:
    needs: [build, test]
    if: ${{ !cancelled() && needs.build.result == 'success' }}
    env:
      DEADHEAT_MODE: ${{ needs.build.outputs.mode }}
      DEADHEAT_RUN_KEY: ${{ needs.build.outputs.run_key }}
    steps:
      - run: deadheat check
```

The first run has no durations and treats every file alike. From the second run
on the plan uses what the lanes measured.

## Good to know

- **Lanes should have the same number of cores.** Slower, faster or late
  machines of that size are evened out by pulling. Lanes with different numbers
  of cores still run and are checked, but end further apart.
- **All lanes of a run get the same options.** `--exclude`, `--include`,
  `--only`, `--max-cases`, `--seed` and `--warnings-as-errors` work as in
  `mix test`. Other options of `mix test` are not supported.
- **Splitting a long file by test has a price.** Its `setup_all` runs on every
  lane that gets some of its tests, and tests that depend on each other can
  fail. `--split-tests off` turns it off.
- **An umbrella project is one suite per application.**

## Status

Version 0.1. Deadheat works with Elixir and ExUnit; other test runners may
follow. The way the plan and the results are kept in the store is written down
in [docs/store.md](docs/store.md) and has a version number, so a later release
can change it without mixing up runs.
