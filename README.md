# Deadheat

Parallel CI lanes that finish together, on any hardware.

A static test split is fixed before the run, so it cannot know which lane
lands on a slow machine. Deadheat lets each lane pull work at run time: a slow
machine claims less often, and all lanes cross the line together.

Status: early. The ExUnit adapter and a local file counter come first.

## How it works

1. **Every lane builds the same batch list.** Each lane has the same inputs:
   the test files and their recorded durations. The planner sorts the files
   longest-first and cuts them into batches by time. The cut is deterministic,
   so no plan is ever distributed.
2. **Batches shrink.** Each batch targets a fixed share of the work still left,
   by default `1 / (2 × lanes)`, down to a floor of a few seconds. Early
   batches are large, the last ones tiny, so lanes finish within seconds of
   each other. Uneven fixed work (see 5) makes the batches smaller.
3. **Lanes share one counter.** "Give me the next batch" is an atomic
   increment keyed by the run. A lane gets back 17, looks up batch 17 in its
   own list and runs those files. A number past the last batch means the run
   is done.
4. **Lanes pull, nothing pushes.** A lane holds the batch it is running and
   the next one. It claims another as soon as every file of the current batch
   has started, so it never runs dry.
5. **A lane with more fixed work pulls less.** Sync files cannot be pulled, so
   each lane gets a fixed share of them. A lane whose share is heavier than the
   others' stops claiming early and leaves them enough work to end when it does.
   It does not come back for the batches it left. If the other lanes never get to
   them, the completeness check fails the run and names them.

   Lanes are expected to have the same number of cores. Sync files and async groups
   are dealt equally over the lanes, and a lane that stops early assumes that the
   others run as many files at a time as it does. With lanes of different sizes
   everything still runs and is checked, but the lanes end further apart, and a
   bigger lane loses more to its share of sync work. Lanes of the same size that are
   merely slower or faster are no problem: pulling evens that out.
6. **A sync file longer than a lane is split by test.** The lanes record how long
   they ran, and how long each test of a sync file of more than 30 seconds took. When
   the tests of a file take longer together than the lanes took last time, the next
   run deals them out over the fixed shares like files. Every lane with some of them
   compiles the file and runs only its own. One lane also runs the tests that are new
   since then, so none is left out or run twice. A shorter file stays whole: its lane
   pulls less (see 5) and ends with the others anyway.

For a 10-lane suite of about 11,000 files with even fixed shares this is roughly
80 claims per run.

## Safeguards

- **List hash in the run key.** The key is the CI run, the attempt and a hash
  of the batch list. A lane that built a different list lands on its own
  counter instead of silently running the wrong files.
- **Completeness check.** Each batch is marked done. A final step fails the
  run if any batch was never claimed or never finished, and names it.
- **Replay.** Claims belong to a lane, not a machine. A lane that is run again, as
  with GitHub's "Re-run failed jobs", repeats the batches it claimed that did not
  pass, and its fixed share if that did not pass. What passed does not run again. It
  then claims what no lane has claimed yet, if anything.
- **One mode per run.** Whether a run pulls or falls back to a static split is
  decided once, before the lanes start. A lane that loses the counter mid-run
  fails loudly.

## Parts

| Part | What it does |
| --- | --- |
| Planner | Files and timings in, ordered batch list and its hash out |
| Counter | Atomic claim, done markers and the per-lane claim log |
| Runner adapter | Feeds claimed batches into a live test process; ExUnit first |
| CI integration | Run key, credentials and the completeness gate |

The counter is a behaviour. The first implementation is a local file, enough
to prove the runner side. A shared store for real CI lanes follows.

## ExUnit notes

`mix test` already starts the runner with `ExUnit.async_run/0` and compiles
test files into the running suite, so async modules can be streamed in. Demand
is read from the formatter's `module_started` and `module_finished` events.
Sync modules and async groups only run once loading has finished, so they are
planned statically at first.

Splitting a long sync file has two limits. `setup_all` runs again on every lane that
has a test of its module, and that time is not in the plan. And tests that rely on
another test of their file having run before them can fail, as that one may run on
another lane. Files of async groups are not split. A lane does not show the tests that
other lanes run, not even as excluded.

So Deadheat splits a file only when that can make the run shorter: when the file is
longer than the lanes took. There is no time to set. The decision is one run behind: it
uses the median over the lanes of the last run in which every lane ran all its work to
the end, scaled when the number of lanes has changed. Failed tests do not matter, but a
lane that broke off does, also when it is run again after it had claimed batches. Until
there is such a run nothing is split. `deadheat start` prints the time it used and how
many files it split.

Turn splitting off, with `deadheat start --split-tests off` or
`DEADHEAT_SPLIT_TESTS=off`, when tests of one file depend on each other or when a
long file has a costly `setup_all`. The default is `auto`. The setting holds for all
files of the run. The lanes need none: they run what the plan gives them. With
splitting off they still record what it needs, so that it works in the next run that
has it on.

The recorded tests have two limits. A test that is deleted on a branch stays in the
plans of that branch, ignored but still weighed, until the file passes without it on the
trusted branch. And when a file stops being sync, what was recorded about its tests stays
in the store unused.

A lane runs one ExUnit suite: the batches it claims, then its fixed share. So its
log has one summary, and a formatter that writes a report file covers the whole
lane. `ExUnit.after_suite/1` callbacks run when the lane has recorded what its tests
did. If one raises, the lane fails as under `mix test`, and the completeness check
reports the lane's fixed share as failed. This holds for callbacks registered in the
test helper or while a test file loads. One that a test or `setup_all` registers runs
at the end of the suite, before the lane has recorded its fixed share.

## Milestones

1. Planner, file counter and an ExUnit puller, tried locally on a real suite.
2. A shared counter that separate CI machines can reach.
3. Wired into a real workflow, measuring the gap between the fastest and the
   slowest lane.
4. Timing storage, so no weights file lives in the repository.
5. Adapters for other test runners.
