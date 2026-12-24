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
   each other.
3. **Lanes share one counter.** "Give me the next batch" is an atomic
   increment keyed by the run. A lane gets back 17, looks up batch 17 in its
   own list and runs those files. A number past the last batch means the run
   is done.
4. **Lanes pull, nothing pushes.** A lane keeps its test slots full and a
   small backlog of loaded modules behind them. It claims another batch when
   the backlog runs low, so it never runs dry.

For a 10-lane suite of about 11,000 files this is roughly 80 claims per run.

## Safeguards

- **List hash on every claim.** The first claim of a run records the hash of
  the batch list. A lane that built a different list is refused at its first
  claim, before it runs anything.
- **One run key, kept across retries.** A setup step before the lanes makes
  the key. A retried lane finds its earlier claims under the same key.
- **Completeness check.** Each batch is marked done. A final step fails the
  run if any batch was claimed but never finished, and names it.
- **Replay.** Batches belong to a lane, not a machine. A restarted lane
  reruns the batches it holds that did not pass.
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

## Milestones

1. Planner, file counter and an ExUnit puller, tried locally on a real suite.
2. A shared counter that separate CI machines can reach.
3. Wired into a real workflow, measuring the gap between the fastest and the
   slowest lane.
4. Timing and failure storage, so no weights file lives in the repository
   and known failures run first.
5. Re-claiming batches from lost lanes, so lanes can run on preemptible
   machines.
6. Adapters for other test runners.
