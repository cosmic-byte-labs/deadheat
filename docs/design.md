# Deadheat: design

Deadheat makes parallel CI lanes finish together. Each lane pulls batches of
test files at run time from a shared counter, so a slow machine takes less
work and no lane is left running long after the others.

This document explains the problem, the design, the reasons behind each
choice and what is still open. The README is the short version.

## Terms

| Term | Meaning |
| --- | --- |
| Lane | One of the parallel CI jobs that together run a test suite. Also called a partition or shard |
| Weight | The recorded duration of one test file, in milliseconds |
| Batch | A group of test files that a lane claims and runs as one unit |
| Batch list | The ordered list of all batches for a run. Every lane builds it itself |
| Counter | The shared store. It hands out the next batch number atomically |
| Run key | The counter's key: the CI run, the attempt and the hash of the batch list |
| Claim | One atomic increment of the counter. The number returned is the batch to run |

## The problem

The suite this started from is an ExUnit suite of about 11,600 test files,
split over 10 CI lanes. The split is a static plan, built before the run from
per-file timings kept in a weights file in the repository.

Two things make the lanes uneven, and they stack:

- **The plan itself.** Weights go stale. Files gain tests, change from sync to
  async, or are new and have no weight at all. This layer is fixable by
  refreshing the weights, and was worth about a minute between the fastest and
  slowest lane.
- **The hardware.** The CI provider picks the VM type for each lane
  separately, when it provisions that lane. Speeds differ by up to about 1.5×,
  and the 10 lanes of one run often land on different types. Nothing knows the
  mix before the run starts.

Measured on 124 green full-suite runs over three days:

| How the run's 10 lanes were placed | Runs | Median gap, fastest to slowest lane | Slowest lane ÷ median lane |
| --- | --- | --- | --- |
| All on the slower VM type | 18 | 46 s | 1.07× |
| All on the faster VM type | 54 | 141 s | 1.17× |
| Mixed | 52 | 178 s | 1.29× |

A plan fixed before the run cannot correct for the hardware layer. Only
deciding at run time can. The goal is balanced lane durations, not a faster
individual lane: the run is as slow as its slowest lane.

## The design in one paragraph

Every lane builds the same batch list from the same inputs. The only shared
state is one integer per run. A lane that has capacity increments it, gets a
batch number back, and runs that batch from its own copy of the list. A fast
lane comes back for more sooner than a slow one, so the work divides itself
according to how fast each machine really is.

## The planner

The planner turns test files and weights into the batch list. It is pure and
deterministic: the same inputs give the same batches on every machine,
whatever order the inputs arrive in.

### Why batches, and why sized by time

Claiming one file at a time would mean about 11,600 claims per run, roughly 30
a second across the lanes. Batches bring that to about 80 claims per run,
which makes almost any store good enough.

A batch is sized by predicted time, not by file count. One file takes anywhere
from a few milliseconds to over a minute, so "100 files" says nothing about
how long a batch runs.

### Why batches shrink

Batch size is a trade between two costs:

- **The finish gap.** When the counter runs out, the last batch each lane
  claimed is still running. Lanes finish up to about one batch apart, more on
  a slow machine. Small batches keep this small.
- **Claim overhead.** Each claim is one network call. Even 200 per run is
  negligible.

So large batches only hurt near the end. The planner uses the classic answer,
guided scheduling: each batch targets a fixed share of the work still left.

- The share is `1 / divisor`, and the divisor defaults to twice the number of
  lanes. With 10 lanes each batch targets 1/20 of the remaining work.
- A floor (default 5 s) stops batches from becoming pointlessly small.
- Early batches are large, because there is plenty of time left to absorb
  them. The last batches are tiny, because any of them could be the last one
  running.

For a suite with about 2,100 s of work and 10 lanes:

| Batch | Work left before it | Target |
| --- | --- | --- |
| 1 | 2,100 s | 105 s |
| 2 | 1,995 s | 100 s |
| 3 | 1,895 s | 95 s |
| … | … | … |
| about 60 | about 100 s | 5 s (the floor) |
| about 61 to 80 | | 5 s each |

The divisor and the floor are starting values, not tuned ones. They should be
replayed against real timing data to see which give the smallest finish gap.

### How the list is cut

1. Give every file a weight. A file with no recorded weight gets a default
   derived from the known ones.
2. Sort longest-first, with the path as tie-break so the order is total.
3. Walk down the list. Each batch takes files from the top until it reaches
   its target. Files cannot be split, so a file larger than the target forms a
   batch on its own.

Sorting longest-first does two jobs. The big, indivisible files start early,
while there is time to absorb them, and the smallest files land in the final
small batches, where they fit naturally.

### Nothing is computed at claim time

"1/20 of the remaining work" depends only on how much work is left, not on
which lane asks. So the whole sequence is known before any test runs. That is
what lets every lane compute the list locally, and reduces the shared state to
a counter.

### The list hash

The planner also returns a hash of the batch list. It goes into the run key.
If a lane somehow built a different list (a different weights snapshot, a
different checkout), it lands on its own counter instead of silently running
the wrong files against the shared one. The completeness check then fails the
run.

## The counter

The counter does not know the plan. It knows a run key, hands out integers,
and remembers who took which.

| Operation | What it does |
| --- | --- |
| Claim | Atomic increment for a run key. Returns the batch number and records the lane and attempt that took it |
| Done | Marks a batch as finished |
| Claimed | The batch numbers one lane claimed, for replay |
| Status | Which batches are claimed, done and missing, given the total |

A lane compares the number it gets with the length of its batch list. A number
past the end means the run is exhausted.

### Where the counter lives

For a local trial the counter is a directory on one machine, atomic across OS
processes. Real CI lanes are separate machines, so they need a store they can
all reach. This choice is open. The options considered:

| Option | For | Against |
| --- | --- | --- |
| Reserving a key in the CI cache service | No new vendor and no new credential: every job already holds the cache token. Reserving an entry is atomic on GitHub's own cache | Relies on observed behaviour, not a documented promise. Third-party runner providers serve their own cache backend, which may not be atomic. Needs a race test first |
| A cloud document store with a built-in increment (for example Firestore) | Documented atomic semantics, a real counter, no retry loop | Needs cloud credentials in CI, ideally short-lived ones through OIDC |
| Create-only objects in a bucket | Documented semantics, and the claim record comes for free | One "already exists, try the next" retry per lost race |
| A hosted Redis or similar | `INCR` is exactly the operation | A new vendor in the CI path |
| A small server of our own | Full control, and the natural home for the claim log and timings | Something to run and keep available |

Things that do not work:

- **SQLite, or any local file.** The semantics are right, but the lanes are
  separate machines.
- **Git-based locks.** They need a token that can push to the repository from
  inside pull-request code.
- **GitHub Actions' own features.** Job outputs only flow to later jobs,
  artifacts and caches cannot be changed once written, and `concurrency` only
  queues runs. There is no shared mutable state between running jobs.

### Trust

Test lanes run pull-request code, so any credential a lane holds can be used
by the pull request. The design keeps that harmless: a stolen credential can
only bump counters. That unbalances a run at worst, and the completeness check
makes it visible as a failed run. The counter never holds code, file names or
results.

## The runner adapter

The adapter sits between the counter and the test runner. It claims batches,
feeds their files into the live test process and reports them done.

### Pull, not push

A lane takes work only when it has spare capacity. There is no scheduler
deciding who gets what, and no batch size to tune per machine.

A lane holds two batches: the one running and the next one. It claims a new
batch as soon as every file of the current batch has started. The buffer
exists only to hide compile time and the claim's network call, so test slots
never sit idle waiting. It is kept small so a lane does not hoard work a
faster lane could have taken.

### ExUnit

ExUnit already works as a running server that accepts work.

- `mix test` starts the runner first with `ExUnit.async_run/0`, and only then
  compiles the test files. Each module registers with the ExUnit server as it
  loads, and async modules start running straight away.
- So a lane can compile a claimed file into the running suite at any time,
  and the runner picks it up when a slot frees.
- The demand signal comes from public formatter events. A formatter receives
  `module_started` and `module_finished` for every test module, which is
  enough to know how much loaded work has not started yet.
- When the counter is exhausted, the lane signals that loading is finished and
  waits for the run.

These are partly private internals. They must be checked against the Elixir
version in use, not assumed.

**Sync modules and async groups do not stream.** ExUnit runs them only after
loading is finished. Two ways to handle them:

- Plan them statically, as today. Simplest, but their imbalance stays.
- Pull them too, after the async phase, as successive runs in the same VM.
  Sync work runs one file at a time anyway, so the cost is only the per-run
  overhead.

The first version pulls plain async files only and plans the rest statically.
Sync pulling is added only if measurement shows the sync phase is where the
remaining gap is.

### Other runners

Each runner needs its own way to accept work mid-run: a scheduler for
pytest-xdist, a custom runner for Jest, a queue loop for RSpec. This is most
of the work of supporting a new language, and some runners may not allow it
without forking them.

## Failure handling

- **Completeness.** Every batch is marked done. A final step asks for the
  status and fails the run if any batch is missing, naming it. A lane that
  died holding a batch shows up as claimed but not done.
- **Replay.** A claim belongs to a lane and an attempt, not to a machine: a
  restarted lane lands on a new VM. Restarting a lane reruns exactly the
  batches it claimed and never touches the counter, so the other lanes are
  unaffected.
- **Counter unreachable at the start.** The whole run uses a static split.
  The decision is made once per run, before the lanes start, because lanes
  that each chose their own fallback would skip files or run them twice.
- **Counter lost mid-run.** The lane fails loudly. It does not switch splits.
- **Later.** Batches left unfinished by a dead lane could be re-claimed by
  lanes that are still running.

## Timings

The weights have to come from somewhere, and a file committed to the
repository goes stale and is awkward to refresh.

- Durations are the only input that is not in the source. Whether a file is
  async, sync or grouped can be read from the file itself, and that
  classification was where most of the staleness came from.
- Rebuilding weights from two recent runs took 47 s, almost all of it
  downloading.
- The direction is for lanes to report per-file durations after each batch,
  and for the planner to fetch the latest snapshot, so no weights file lives
  in the repository.
- Every lane of a run must see the same snapshot. Its version belongs in the
  run key, alongside the list hash.

## As a product

Nothing above is specific to one codebase. The parts:

| Part | What it is |
| --- | --- |
| Server | The per-run counter, the claim log, done markers and timing storage. Hosted, or self-hosted as a single binary |
| Planner | One deterministic core that every adapter calls, so all languages cut the same batches |
| Runner adapters | One per test framework. ExUnit first |
| CI integration | Thin wrappers for the CI systems: environment, credentials and the completeness gate |

A possible server API:

| Endpoint | Purpose |
| --- | --- |
| `POST /runs/{run_key}/claim` | Atomic increment. Returns the batch number, or done past the last batch |
| `POST /runs/{run_key}/done` | Marks a batch complete |
| `GET /runs/{run_key}/lanes/{lane}` | The batches a lane claimed, for replay |
| `GET /runs/{run_key}/status` | Total, claimed, done and missing |
| `GET` and `POST /suites/{suite}/timings` | The latest per-file durations |

How it differs from what exists:

| Option | How it splits | Gap |
| --- | --- | --- |
| Knapsack Pro Queue Mode | A hosted queue. The server holds the plan and the file list | Ruby and JavaScript only. Test names live on their server |
| Static timing splits | A fixed plan from past timings | Cannot adapt to machine speed at run time |
| Deadheat | The plan is computed in the lane. The server is a counter | Any runner, private by design, close to free to operate, self-hostable |

Other products in this space have not been researched in depth.

The counter costs almost nothing to run. The value is in the adapters, the
timing history and what it shows: the slowest files, flaky lanes and imbalance
over time.

## Risks

- Test runners differ, and some may not accept work mid-run.
- Determinism across lanes depends on every lane seeing the same inputs.
- Sitting in someone's critical CI path demands high availability and an
  unambiguous fallback rule.
- The ExUnit adapter leans on runner internals that can change between Elixir
  versions.

## Open questions

- Which divisor and floor give the smallest finish gap on real timing data.
- Whether batches built from weights that are a few days stale still balance.
  The shrinking tail should absorb the error; this needs a replay to confirm.
- Where the shared counter lives.
- Whether sync files and async groups need pulling at all.
- Whether the planner should be a shared native core from the start, or be
  ported once the ExUnit side is proven. It is Elixir for now.

## Milestones

1. Planner, file counter and an ExUnit puller, tried locally on a real suite.
2. A shared counter that separate CI machines can reach.
3. Wired into a real workflow, measuring the gap between the fastest and the
   slowest lane against the numbers above.
4. Timing storage, so no weights file lives in the repository.
5. Adapters for other test runners.
