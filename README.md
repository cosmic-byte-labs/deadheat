# Deadheat

Parallel CI lanes that finish together, on any hardware.

A static test split is fixed before the run, so it cannot know which lane
lands on a slow machine. Deadheat lets each lane pull work at run time: a slow
machine claims less often, and all lanes cross the line together.

It is an Elixir library for the test jobs, a small Rust program that plans
and checks a run, and one Redis.

Status: early. The ExUnit adapter and a local file store come first.

## How it works

1. **One step cuts the plan.** Before the lanes start, `deadheat start`
   reads the recorded duration of every test file, sorts the files
   longest-first and cuts them into batches by time. It writes the plan to
   a Redis.
2. **Batches shrink.** Each batch targets a fixed share of the work still left,
   by default `1 / (2 × lanes)`, down to a floor of a few seconds. Early
   batches are large, the last ones tiny, so lanes finish within seconds of
   each other.
3. **Lanes pull, nothing pushes.** A lane claims a batch, runs its files and
   claims the next when it has room. A slow machine claims less often, so it
   does less of the work.
4. **Lanes write back what they measured.** After each batch a lane stores
   how long each file took. The next run's plan is cut from that.

For a 10-lane suite of about 11,000 files this is roughly 80 claims per run.

## Safeguards

- **Known failures first.** Files that failed on the branch's last run go
  out first, in small batches. If one fails again, the run stops handing
  out work. An optional gate runs them on one machine before the lanes
  start.
- **One run key, kept across retries.** The start step makes the key. A
  retried lane finds its earlier claims under the same key.
- **Completeness check.** Each batch is marked done. `deadheat check` fails
  the run if any batch was not finished, and names it.
- **Replay.** Batches belong to a lane, not a machine. A restarted lane
  reruns the batches it holds that did not pass.
- **One mode per run.** Whether a run pulls or falls back to a static split is
  decided once, before the lanes start. A lane that loses the store mid-run
  fails loudly.

## Parts

| Part | What it does |
| --- | --- |
| Program | `deadheat start` and `deadheat check`, one executable in Rust with nothing to install. Holds the planner |
| Store | Atomic claim, leases, done markers and the durations, in Redis |
| Runner adapter | Feeds claimed batches into a live test process; ExUnit first |
| Mix tasks | The lane run, the gate and setup |

The store is a behaviour. The first implementation is a local file, enough
to prove the runner side. Redis for real CI lanes follows.

## ExUnit notes

`mix test` already starts the runner with `ExUnit.async_run/0` and compiles
test files into the running suite, so async modules can be streamed in. Demand
is read from the formatter's `module_started` and `module_finished` events.
Sync modules and async groups only run once loading has finished, so they are
planned statically at first.

## Milestones

1. Planner, file store and an ExUnit puller, tried locally on a real suite.
2. The Redis store and the program, with the start step and the end check.
3. Wired into a real workflow, measuring the gap between the fastest and the
   slowest lane.
4. History in the store, so no weights file lives in the repository.
   Known failures first, with the stop rule and the gate.
5. Leases and re-claiming batches from lost lanes, so lanes can run on
   preemptible machines.
6. Adapters for other test runners.
