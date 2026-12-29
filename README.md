<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-name-dark.svg">
    <img src="docs/images/logo-name.svg" width="315" height="56" alt="Deadheat">
  </picture>
</h1>

**Parallel test lanes that finish together.**

A parallel test run is only as fast as its slowest machine. Deadheat lets every
CI machine pull tests as it goes: a slow or late machine runs fewer, a fast one
runs more, and all of them finish together.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/facts-dark.svg">
  <img src="docs/images/facts.svg" width="527" height="26" alt="Elixir and ExUnit · one Redis or Valkey server · no service to run">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/slow-machine-dark.svg">
  <img src="docs/images/slow-machine.svg" alt="Example: with one slow machine and one late machine a fixed split ends after 14:15 minutes and Deadheat after 11:48">
</picture>

*Example: four lanes. One lands on a slower machine and another starts late. A fixed split hands each a quarter of the tests regardless, so the run waits on both while the other machines sit idle. With Deadheat the slow and the late machine run fewer tests, the others absorb the difference, and all four finish close together.*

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
  <img src="docs/images/faster-machine.svg" alt="Example: with two faster machines a fixed split still ends after 11:42 minutes and Deadheat after 9:57">
</picture>

*Example: two of the four lanes land on newer machines with the same core count. Under a fixed split they finish their quarter of the tests early and the extra speed goes unused. With Deadheat they free their cores sooner, claim more tests, and shorten the whole run.*

### When a lane starts late

Runners rarely come up at the same moment. One waits in a queue, another takes
longer to restore its cache.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/late-lane-dark.svg">
  <img src="docs/images/late-lane.svg" alt="Example: with one lane starting two minutes late a fixed split ends after 12:02 minutes and Deadheat after 10:41">
</picture>

*Example: one machine starts two minutes late. Under a fixed split, the run ends almost two minutes late. With Deadheat the other lanes work through the queue of tests in the meantime, leaving less for the latecomer.*

### When you're fixing a red build

After a failed run, the next push is usually the fix, and you want to know
whether it worked now, not after most of the test suite has run. Deadheat moves the test files that failed to the front of the next plan on that branch. This applies to
files that run alongside others; a file with `async: false` keeps its place in
its lane's share.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/failed-first-dark.svg">
  <img src="docs/images/failed-first.svg" alt="Example: a failing test is reported 6:52 minutes into the first run and 0:58 into the next">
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
  <img src="docs/images/how-it-works.svg" alt="Three steps beside the store, which holds timings from earlier runs, this run's plan and its results. One, plan the run: deadheat start, one job before the lanes, reads timings and writes the plan. Two, run the tests: every lane runs mix deadheat.test, takes batches and reports results. Three, check the run: deadheat check, one job after the lanes, reads the plan and the results.">
</picture>

*The plan is made once and kept in the store. Lanes only take from it. Nothing
is pushed to a lane, and no lane talks to another.*

1. **Plan the run.** `deadheat start` runs once, in a job before the lanes, such
   as the build job. It lists the test files, weighs them with the durations of
   earlier runs and writes the plan to the store.
2. **Run the tests.** Every lane runs `mix deadheat.test`: one ordinary ExUnit
   suite that takes batches of test files from the plan and reports its results.
3. **Check the run.** A last job runs `deadheat check`, which fails the build if
   a test file never ran.

### The plan

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/how-it-works-plan-dark.svg">
  <img src="docs/images/how-it-works-plan.svg" alt="deadheat start sorts your test files two ways. Async tests go into one queue any lane takes from, with what failed last time first and then the longest. Sync tests, the ones marked async: false, are split evenly into one share per lane, which the lane runs after its batches.">
</picture>

Test files that can run alongside others are cut into one queue of batches. The
files that failed in the last run on the branch come first. After them the
batches shrink: the first are large and the last are tiny, so the lanes end
close together.

Files with `async: false` and async groups cannot be pulled into a running
suite, so they stay out of the queue. Every lane gets a share of them up front,
evened out by duration.

### The run

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/how-it-works-run-dark.svg">
  <img src="docs/images/how-it-works-run.svg" alt="The queue holds eleven numbered batches, largest first. Lane 1 runs batches 1, 4, 7, 8 and 11. Lane 2, on a slow machine, runs only batches 2 and 5. Lane 3 starts late and runs batches 3, 6, 9 and 10. Each lane then runs its own sync tests, and all three finish close together.">
</picture>

A lane claims the next batch when every module it has loaded has started and a
core is free. A faster lane claims more often; a slow lane or one that starts
late claims less. A lane with a heavier share of run-alone files stops claiming
batches earlier. The lanes record durations for the next run.

A file with `async: false` that takes longer than a whole lane is split by test
over the lanes, so it cannot become the floor of the run time. The store layout
and every rule are written down in [docs/store.md](docs/store.md). How a lane
drives ExUnit, and the limits of splitting a file, are in
[docs/exunit.md](docs/exunit.md).

## Quick start

You need three things:

- Elixir 1.20 or later.
- The `deadheat` program. It is a single file with nothing to install beside
  it. The [releases page](https://github.com/cosmic-byte-labs/deadheat/releases)
  has it for Linux on x86-64 and on arm64.
- A [Redis](https://redis.io) server, version 5 or later, or a
  [Valkey](https://valkey.io) server, that all CI jobs of a run can reach.
  Both are small in-memory databases, and most cloud providers offer one as a
  managed service. Deadheat uses it as its store: the place where the plan,
  the results and the timings are kept.

Add the library to the test dependencies:

```elixir
{:deadheat, github: "cosmic-byte-labs/deadheat", tag: "v0.1.0", only: :test}
```

Download the program in the CI jobs that plan and check the run:

```sh
curl -fsSL -o deadheat https://github.com/cosmic-byte-labs/deadheat/releases/download/v0.1.0/deadheat-x86_64-linux
chmod +x deadheat
sudo mv deadheat /usr/local/bin/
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

## License

Apache License 2.0. See [LICENSE](LICENSE).
