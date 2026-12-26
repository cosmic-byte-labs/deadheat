# Deadheat: design

Deadheat makes parallel CI lanes finish together. Each lane pulls batches of
test files at run time from a shared store, so a slow machine takes less
work and no lane is left running long after the others.

It is a library, a small program and one Redis. The library is a test
dependency of the project and runs inside the test jobs. The program plans
a run before the lanes start and checks it afterwards. The Redis is the
shared memory between the lanes of a run and between runs. There is no
server of our own.

This document explains the problem, the design, the reasons behind each
choice and what is still open. The README is the short version.

## Terms

| Term | Meaning |
| --- | --- |
| Lane | One of the parallel CI jobs that together run a test suite. Also called a partition or shard |
| Weight | The recorded duration of one test file, in milliseconds |
| Batch | A group of test files that a lane claims and runs as one unit |
| Plan | The ordered list of all batches for a run. The start step cuts it once and stores it |
| Store | The Redis. It holds the history, and for each run the plan and who holds which batch |
| Program | `deadheat`, one self-contained executable with the commands `start` and `check`. It needs nothing installed on the machine |
| Start step | `deadheat start`, once per run before the lanes: decide the mode and cut the plan |
| End step | `deadheat check`, once after the lanes: fail the run unless every batch is done |
| Gate | An optional step between the start step and the lanes that runs last time's failed files, so a run that still fails never starts its lanes |
| Stop | What the store records when a file that failed last time fails again. Lanes then get no more batches |
| Run key | The store's key for one run. The start step makes it, and it stays the same when a lane is retried |
| Claim | One atomic request for work. The answer is a batch and its files |
| Lease | The time limit on a claim. The lane renews it for as long as it is alive |
| Orphaned batch | A batch that is not done and whose lease has run out |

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

Before the lanes start, one step cuts the test files into batches by recorded
duration and writes that plan to the store. Each lane then claims a batch,
runs it, and claims the next when it has room. A fast lane comes back sooner
than a slow one, so the work divides itself according to how fast each
machine really is. After each batch the lane writes back how long every file
took, which is what the next run's plan is cut from.

## A run from start to end

1. **Start step, once.** It checks that the store can be reached, makes the
   run key, lists the test files, reads durations and last time's failures,
   cuts the plan and writes it to the store. Last time's failed files are
   the first batches.
2. **The lanes start.** Each starts the test runner and claims a batch. If
   a file that failed last time fails again, the run is stopped: lanes get
   no more batches (see Failures first).
3. **A lane runs its batch** and claims the next one when it has room.
4. **After each batch** the lane marks it done, with pass or fail, and
   writes the duration of each file.
5. **If a lane dies,** its batch is not marked done. Once its lease runs
   out, another lane gets it.
6. **When no batch is left** the lanes finish, close together, because the
   last batches are tiny.
7. **End step, once.** It fails the run if any batch is not done.

## The planner

The planner turns test files and weights into the plan. It is pure and
deterministic: the same inputs give the same batches.

### Why batches, and why sized by time

Claiming one file at a time would mean about 11,600 claims per run, roughly 30
a second across the lanes. Batches bring that to about 80 claims per run.

A batch is sized by predicted time, not by file count. One file takes anywhere
from a few milliseconds to over a minute, so "100 files" says nothing about
how long a batch runs.

### Why batches shrink

Batch size is a trade between two costs:

- **The finish gap.** When the plan runs out, the last batch each lane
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

### How the plan is cut

1. Give every file a weight. A file with no recorded weight gets the median
   of the known ones, or 1 s when no weight is known at all.
2. Set aside the files that failed last time (see Failures first).
3. Sort the rest longest-first. Ties are broken by the SHA-256 hash of the
   path, compared byte by byte, so the order is total. Paths are relative to
   the project root and use forward slashes.
4. Walk down the list. A batch takes the next file while the file still fits
   under its target. A batch always takes at least one file, so a file larger
   than the target forms a batch on its own.

Sorting longest-first does two jobs. The big, indivisible files start early,
while there is time to absorb them, and the smallest files land in the final
small batches, where they fit naturally.

The tie-break is a hash and not the path itself because of files without a
recorded weight. They all get the same default, so they tie, and the
tie-break alone decides their order.

- **Path order clusters folders.** Neighbours in the alphabet land in the
  same batch. A batch can then be one whole folder of slow tests and weigh
  far more than its predicted time.
- **Hash order is a repeatable shuffle.** The hash depends only on the path,
  and each batch gets a mix of folders.
- **It is one rule for every run.** On a suite with history it rarely
  decides anything, because recorded durations seldom tie. It matters when
  many files are unknown at once: the first run, a large set of new tests,
  or lost history.

### The plan is cut once

"1/20 of the remaining work" depends only on how much work is left, not on
which lane asks or when. So the whole sequence is known before any test runs.
The start step cuts it, and a claim is only a lookup.

An earlier design had every lane cut the same plan for itself, so the shared
state was a bare counter and never held a file name. That needed every lane
to agree exactly on files, weights and planner version, a hash to police the
agreement, and a planner port for every language. Its one visible benefit
was keeping file names off a hosted server, which is no longer a goal.

### Failures first

A developer who has pushed a fix wants to know one thing first: is the
failure gone? Files that failed in the branch's last run are therefore run
before everything else.

**Cut first, into small batches.**

- The failed set is first reduced to files that still exist. A file that
  was deleted or renamed since it failed is dropped from the set.
- The failed files are cut on their own, ahead of everything else, at the
  floor size. A batch is then usually one or a few files.
- Each lane's first claim gets one of these, so the failed files run on all
  lanes at once and report within the first seconds of testing.
- A sync or grouped file that failed stays in its lane's fixed share in the
  first version and is not moved forward.

**The stop rule.** When a file from the failed set fails again, the lane
tells the store and the store stops the run.

- Every later claim is answered "stopped". A lane finishes the modules it
  is running, takes nothing new and exits with the result of its own tests.
- The end step fails the run and names the file.
- Only a repeat failure stops a run: the file failed in the branch's last
  run and fails again now. A first failure never does, so one flaky test
  does not cut a run short.
- A stop holds for the attempt it happened in. When lanes are restarted,
  the first claim from the new attempt clears it and the run goes on from
  where it stopped.
- It can be switched off, for teams that want every run to report every
  failure.

The lanes have all started by then and have paid their setup. What the stop
saves is the rest of the test time, and it delays nothing when the fix
worked.

**The gate, off by default.** The gate runs the failed batches on one
machine before any lane exists.

- It is a command of the library, not of the program, because it has to
  run tests. It runs after the start step and before the lanes.
- It acts as a lane that claims only the failed batches. It runs them,
  marks them done and writes their results and durations like any lane.
- If one fails again, the gate fails and the lanes never start. One runner
  gives the answer, not ten. This matters most where runners are limited
  and shared with other work.
- If all pass, the batches are already done and the lanes start with the
  rest.
- When the failed batches are predicted to take longer than a limit
  (default 60 s), the gate does nothing and leaves them to the lanes.
- It is an ordinary test run of named files, so it could cover sync and
  grouped files too. That is not in the first version.

The gate is only worth switching on where a job that can already run tests
sits in front of the lanes: test code compiled, and the services the tests
need, such as a database. There it costs its own test time and nothing
else.

In a workflow whose lanes start straight away and build for themselves, a
gate needs a job of its own. That job pays the full setup before its first
test, and the lanes pay it again. Measured on the suite this started from,
setup was 1.5 to 2 minutes per job, so every run after a failure would
start its tests that much later. The stop rule is the better fit there.

What none of this catches: a test that fails only next to certain other
tests, or only sometimes. It can pass early and fail later in a lane, as it
could before.

### Files are not split

A file is the smallest unit, so one very slow file sets a floor on the finish
gap. Knapsack Pro splits slow RSpec files by individual test. Here the start
step would have to list a file's tests, and ExUnit only knows them once it
has compiled the file. Splitting by test is therefore parked, not planned.

## The store

### What it holds

| Data | Lives | Content |
| --- | --- | --- |
| Suite durations | Until overwritten | For each file path, its current weight. Written by runs on trusted branches, by default the main branch |
| Branch durations | 14 days after the branch's last run | The same, for files this branch has run |
| Branch failures | 14 days after the branch's last run | The files that failed when this branch last ran them |
| Run plan | 7 days | The batches of one run, each with its files and predicted time, and each lane's fixed share |
| Run state | 7 days | The next batch to hand out, who holds each batch and until when, and pass or fail for each done batch |

For the suite above, the durations are about a megabyte and so is one run's
plan. These are estimates, not measurements. The lifetimes are starting
values and can be set.

Requirements and limits:

- **Redis 5 or later, or Valkey.** The scripts read the clock and then
  write, which older versions do not allow.
- **Cluster.** All keys of one run share a key tag, and every script names
  its keys up front, so the store can be a Redis cluster. History keys have
  a different tag, so writing history is a separate call from done.
- **The clock is wall time.** If the store's clock jumps forward by more
  than a lease, live batches look orphaned for a moment and may run twice.
  That is harmless (see Lost lanes).

### Operations

Each is one script that the store runs atomically. Time comes from the
store's own clock, never from a lane's.

| Operation | What it does |
| --- | --- |
| Claim | Hands out one batch and records the lane that holds it. Answers with a batch and its files, "wait", "finished" or "stopped" |
| Renew | Extends the leases of the batches a lane holds |
| Release | Gives back a lane's unfinished batches at once |
| Done | Marks a batch as finished, with pass or fail |
| Stop | Records that the run is stopped, with the file and the attempt |
| Held | The batches one lane holds and their markers, for replay |
| Status | Which batches are held, done and missing |

A claim is answered "stopped" when the run is stopped in the caller's
attempt. A claim from a later attempt clears the stop. Otherwise it is
answered in this order:

1. An orphaned batch, when there is one (see Lost lanes).
2. Otherwise the next batch that has never been handed out.
3. Otherwise "wait" when some pulled batch is not done yet, with those
   batches and how long to wait before asking again.
4. Otherwise "finished".

Fixed shares do not count in steps 3 and 4. Only their own lane can run
them, so no other lane should wait for them. Only the end step checks them.

Rules for the other operations:

- **Only the holder acts.** Renew, release and done act only on batches the
  calling lane holds. A lane that lost a batch to another lane cannot
  release, renew or finish it. Done answers whether it was applied, and a
  lane whose done was refused does not write that batch's history.
- **Passed is final, failed is not.** The holder can replace a failed
  marker with a passed one. That is what a restarted lane does when it
  reruns a batch that failed (see Replay). A passed marker never changes.
- **Renew revives a lapsed lease.** If a lane's lease ran out but no other
  lane has taken the batch, its next renew restores it.
- **An orphan never goes back to the lane that held it.** A claim skips
  those. On ExUnit a file that was already loaded in a VM is silently not
  loaded again, so handing the same lane its own batch would run nothing.

### The program

The start step and the end step run on machines that only plan and check.
In many workflows that is a small job with no Elixir on it and no compiled
project. So both are commands of one program, `deadheat`, written in Rust and
shipped as a single executable.

- **Nothing to install.** The workflow downloads one file, pinned to a
  version and a checksum. No language runtime is set up to run it.
- **It never loads the project.** It reads file paths and talks to the
  store. It does not run tests and does not hand out batches.
- **The same program serves every test runner.** A team on another
  language does not need Elixir to plan a run.
- **It should take a second or two.** The work is one download, a listing
  of the test folder, two or three calls to the store that move about a
  megabyte each way, and a sort. This is an estimate, not a measurement.
  The job's own checkout takes far longer than the step.

`deadheat start`:

1. Checks that the store can be reached. If not, it prints the mode
   "static" and ends.
2. Takes the test files of this run: from patterns it is given, by default
   `test/**/*_test.exs`, or from a list on standard input when the workflow
   has already selected the files.
3. Reads the durations, the kind of each file and the branch's failed set.
4. Cuts the plan and writes it to the store under the run key.
5. Prints the run key and the mode, pull or static, for the lanes.

`deadheat check` is the end step (see Failure handling).

The library keeps everything that runs inside a test job: claiming, the
runner adapter, writing results, the static split, the gate and the setup
task.

What the two share is the layout of the data in the store, and nothing
else. The plan carries the layout's version, and a lane that finds a
version it does not know fails with a message to update. The static split
is computed by the lanes alone, so that rule exists once.

The cost is two codebases in two languages, released together.

Why Rust: the program is small, Rust builds one self-contained executable
per platform that starts in milliseconds, and it has a mature Redis client.
Go would do as well. Elixir was the first choice and was dropped because it
needs the Erlang runtime set up in the job before it can run.

### The run key and the start step

The start step runs once, before the lanes, and passes two things to them as
job outputs: the mode (pull or static, see Failure handling) and the run key.

The run key is the suite name, the CI run's ID and the attempt in which
the start step itself ran. The suite name keeps two suites in one workflow
apart. The key must survive a retry of a single lane, and must change when
the whole run is started again. Building it in the start step gives both:
when only failed jobs are rerun, the start step does not run again and its
outputs are reused; when everything is rerun, it runs again and makes a new
key. This is how GitHub Actions behaves, and it has to be confirmed for each
CI system. The end step needs the same two outputs.

The start step is one command in any job that runs before the lanes. It
needs a checkout and the store credential, and takes seconds. A workflow
that already has a planning job puts it there; otherwise it gets a small
job of its own.

A third way is not designed: no start step, with the first lane to reach the
store cutting the plan. It saves the job, but a lane cannot tell a retry of
itself from a rerun of the whole run, so it has no safe run key.

### Why Redis

The store needs four things: an atomic claim, leases that depend on time,
data that expires by itself, and to be reachable from every lane.

- **It fits the data.** A run's plan and state are worth nothing after a few
  days. Redis expires keys by itself and has no schema to migrate when the
  library changes.
- **A team can rent one.** Managed Redis is sold by every cloud and several
  specialised hosts. Nothing of ours has to be deployed or kept running.
- **Losing it is cheap.** The next run is a blind one (see The first run)
  and rebuilds the durations. Nothing breaks.
- **Any server that speaks the Redis protocol and runs scripts will do,**
  including Valkey.

It must be one long-lived instance, set to save to disk. A Redis started
inside a CI job is private to that job and forgets everything afterwards.

What it gives up is reports over time. The store keeps the current weight of
each file, not every past run, so it cannot answer which files got slower
this month.

The options considered:

| Option | For | Against |
| --- | --- | --- |
| Redis | The points above | A team has to provide one. The credential in a lane can do anything in it (see Trust) |
| A small server of our own with Postgres | Durable history and reports. Hides the store from the lanes, so access can be narrowed per run | Two things to run instead of one, and one of them ours to maintain and upgrade with migrations |
| Reserving a key in the CI cache service | No new vendor and no new credential | Relies on observed behaviour, not a documented promise. No leases, and entries cannot be changed once written |
| Create-only objects in a bucket | Documented semantics | No time-based leases without extra machinery, one retry per lost race |
| A cloud document store | Documented atomic operations | Cloud credentials in CI, and ties the library to one cloud |

Things that do not work:

- **SQLite, or any local file.** The semantics are right, but the lanes are
  separate machines. A local file store is still used for trying the runner
  side on one machine.
- **Git-based locks.** They need a token that can push to the repository from
  inside pull-request code.
- **GitHub Actions' own features.** Job outputs only flow to later jobs,
  artifacts and caches cannot be changed once written, and `concurrency` only
  queues runs. There is no shared mutable state between running jobs.

The library reaches the store through one small interface, so a second kind
of store can be added without touching the planner or the adapter.

### Trust

Test lanes run pull-request code, so the store credential a lane holds can
be used by the pull request. With a bare Redis that credential can do
anything in it.

- **What pull-request code could do.** Mark batches done in another run, so
  those files never run and the end step still passes. Write false durations
  or claim to be on the main branch. Delete everything.
- **Why that is acceptable here.** The team runs the store for itself, and
  the people who can open pull requests with access to its secrets are its
  own members. They could as easily delete tests.
- **Keep the blast radius small.** Use a Redis that holds nothing else, or a
  Redis user limited to Deadheat's key prefix.
- **Pull requests from forks get no credential.** CI systems withhold
  secrets from them. Their start step cannot reach the store, so those runs
  use the static split. They can neither read nor damage the store.
- **If this is not enough.** The answer is a small server in front of the
  store that issues a token for one run. It is not built.

## The runner adapter

The adapter sits between the store and the test runner. It claims batches,
feeds their files into the live test process and reports them done.

### Pull, not push

A lane takes work only when it has spare capacity. There is no scheduler
deciding who gets what, and no batch size to tune per machine.

Capacity is counted in test slots, not in batches. A lane runs as many test
modules at once as the runner allows (`max_cases` on ExUnit) and keeps a
small backlog of modules that are loaded but not started. It claims the next
batch when the backlog falls below one slot-full, a starting value.

- The backlog exists only to hide compile time and the claim's network call,
  so test slots never sit idle waiting.
- It is kept small so a lane does not hoard work a faster lane could have
  taken.
- An earlier draft said a lane holds two batches and claims when every file
  of the current batch has started. That fails on the early batches, which
  hold one or two large files: a lane with 16 slots either claims a dozen
  batches in the first second, or is capped at two and leaves most slots
  idle.

A lane therefore holds a varying number of batches: all those with a module
running, plus the backlog.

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
- The same events give the durations. A file's duration is the time from
  `module_started` to `module_finished`, summed over the modules it defined.
- When a claim answers "wait" or "finished", the lane signals that loading is
  finished and the runner moves on to the work that does not stream. The
  adapter keeps renewing leases and marking batches done while that runs.

Checked against the Elixir 1.20.5 source:

- **The streaming calls are public.** `ExUnit.async_run/0`,
  `ExUnit.await_run/1`, the formatter events and
  `Kernel.ParallelCompiler.require/2` are public API, and `mix test` itself
  uses them in this order.
- **`mix test` has no hook for streaming files in.** The adapter needs its
  own Mix task that repeats `mix test`'s setup: compiling, starting the app,
  loading `test_helper.exs` and setting the exit status.
- **Files are not modules.** A file can define several test modules or none,
  and a parameterized module sends one pair of events per parameter set. The
  adapter has to count the modules a file produced, not files.
- **`max_failures` drops events.** Once the limit is reached,
  `module_finished` is not sent for modules already started. The adapter must
  not wait for it, or it hangs.
- **A second run in the same VM works.** After a run ends the ExUnit server
  accepts modules again. Each run starts the formatters afresh, prints its
  own summary, overwrites the failures manifest and calls the `after_suite`
  callbacks again. A suite whose callbacks expect to run once may not like
  that; this has not been tried on a real suite.

- **Parameterized modules run at the same time.** The sets of one module
  can occupy several slots at once. Start times must be kept per module and
  parameter set, or they overwrite each other.
- **A `setup_all` failure is on the module.** The module's state is failed
  and its tests are marked invalid, not failed. A file has failed when
  either the module or one of its tests has.
- **Module paths are absolute.** They must be made relative to the project
  root before they are written, to match the paths in the plan.
- **Events arrive asynchronously.** Durations are measured when the
  formatter receives the events, which is close enough unless it backs up.

These lean on runner internals. They must be checked again for each Elixir
version, not assumed.

**Sync modules and async groups do not stream.** ExUnit runs them only after
loading is finished. Two ways to handle them:

- Give each lane a fixed share of them. Simplest, but their imbalance stays.
- Pull them too, after the async phase, as successive runs in the same VM.
  Sync work runs one file at a time anyway, so the cost is only the per-run
  overhead.

The first version pulls plain async files only. The start step divides the
rest into one fixed share per lane and stores the shares in the plan. A
share is marked done like a batch, but only its own lane can take it.

The start step does not read test files, so it takes each file's kind
(async, sync or grouped) from the store, where the lanes record it with the
durations. A file with no record is planned as async. A wrong kind costs
balance, not correctness: ExUnit runs the file by what the file says, in
the lane that loaded it. Sync
pulling is added only if measurement shows the sync phase is where the
remaining gap is, or when lanes have to be fully disposable (see Lost
lanes).

### Other runners

Each runner needs its own way to accept work mid-run: a scheduler for
pytest-xdist, a custom runner for Jest, a queue loop for RSpec. This is most
of the work of supporting a new language, and some runners may not allow it
without forking them.

The planner, the program and the store scripts exist once. An adapter for
another language needs a client for the store operations, the static
split, and the runner integration.

## Failure handling

- **Completeness.** Every batch and every fixed share is marked done. The
  end step asks for the status and fails the run if any is missing, naming
  it. A lane that died holding a batch shows up as held but not done.
- **The end step runs only for a pulled run.** In static mode there is no
  plan to check and it passes. When the start step or the gate failed, it
  does not run. An empty plan or an empty fixed share counts as done. A
  stopped run fails, with the file that stopped it.
- **A lane's own exit code judges its tests.** A lane fails when any test it
  ran failed. The pass or fail on a done marker never turns a red run green;
  it only saves work on a retry.
- **Replay.** A batch belongs to a lane, not to a machine: a restarted lane
  lands on a new VM. It asks which batches it holds and reruns those that
  are not marked passed, renewing their leases and marking them done like
  any other lane. The same goes for its fixed share. If the run is still
  going it then claims new work as usual.
- **Store unreachable at the start.** The whole run uses a static split. The
  start step decides this once per run, because lanes that each chose their
  own fallback would skip files or run them twice. Knapsack Pro lets each
  node fall back on its own and has to switch that off for retried nodes,
  for this reason.
- **The static split needs no store.** Each lane sorts the test files by the
  hash of their path and takes every file whose position matches its lane
  number. It is a split by file count, so it is less even than a timed one,
  but it needs nothing shared and it is only the fallback.
- **Store lost mid-run.** The lane retries the call a few times with growing
  pauses, then fails loudly. It does not switch splits.
- **A lane retried after the run has expired.** Its run key is gone from the
  store. It fails with a message to rerun the whole run.
- **Lost lanes.** Batches left unfinished by a dead lane are re-claimed by
  the lanes that are still running. The next section describes how.

### Lost lanes

Preemptible machines are much cheaper than regular ones, but can vanish in
the middle of a run. With a static split a lost lane takes its whole share of
the suite with it. With pulling, a lost lane holds only the batches it was
running and a small backlog, and the other lanes can finish them. That is
what makes a lane disposable.

- **Leases.** A claim is a lease, not a permanent grant. A lane renews all
  its leases with one call, by default every 10 s, and a lease lasts 30 s. A
  batch that is not done and whose lease has run out is orphaned. Renewals
  are more calls than the claims themselves, and still few.
- **Orphans go first.** A claim hands out an orphaned batch before any new
  one, and moves it to the lane that asked. A lane lost early held the
  largest batches and the known failures, and those must not be left for the
  end of the run.
- **Lanes stay to the end.** A lane that is told to wait asks again after
  the pause the store gave it, until the answer is "finished". A batch
  orphaned late then still finds a taker. In a healthy run the wait is the
  finish gap, a few seconds. When a lane dies near the end, the lease time
  comes on top.
- **The wait has a limit.** A waiting lane gives up after a fixed time,
  by default 10 minutes, and exits with the result of its own tests. The
  end step then fails the run and names the batch. The limit is not derived
  from predicted batch times: the last batches are predicted at 5 s, less
  than one lease.
- **Release on notice.** Providers usually warn a machine shortly before
  they take it. A lane that gets the signal releases its unfinished batches
  at once, so nobody waits for the lease to run out.
- **Double runs are harmless.** A lane presumed dead may only be slow or cut
  off, and may finish a batch that another lane has taken. Only the done
  marker of the lane that now holds the batch counts. The other is refused,
  together with its timings. Each
  lane still fails on its own test failures, so a failure in either copy
  fails the run.
- **Replay follows ownership.** A re-claimed batch belongs to its new lane. A
  restarted lane does not run it again.

On ExUnit a lane has usually finished loading by the time a late orphan
turns up, because it has gone on to its sync work. It runs the re-claimed
batch as a further run in the same VM, with the caveats listed under ExUnit.

The lease time, the renewal interval and the wait limit are starting values,
not tuned ones.

What this does not cover:

- **Fixed shares.** Sync modules and async groups are pinned to their lane
  in the first version, so no other lane can take them over. The share of a
  lost lane still needs that lane to be restarted. Fully disposable lanes
  need sync work to be pulled too.
- **The lost job itself.** Re-claiming finishes the test work, but the lost
  lane's CI job has still failed. Some CI systems retry a lost job by
  themselves, others need a manual rerun. The restarted lane finds its
  finished batches marked passed and its unfinished ones taken over, so it
  only reruns its fixed share.

## History

The weights have to come from somewhere, and a file committed to the
repository goes stale and is awkward to refresh. So the lanes write what
they measure to the store, and the start step reads it.

- **Written after each batch.** The lane writes the duration of each file it
  ran, whether it failed, and its kind: async, sync or grouped. The kind
  was where most of the staleness of the old weights file came from. The
  lane knows it for certain, because ExUnit has just run the file.
- **Smoothed.** A file's stored weight moves a third of the way towards each
  new measurement, so one odd run does not distort it. The fraction is a
  starting value. The store does the update in one script, so two runs
  finishing the same file do not lose each other's measurement.
- **Only a passing file updates its weight.** A file that fails often stops
  early, and a few broken pushes would shrink its weight to a fraction.
- **Two levels.** A run on a trusted branch, by default the main branch,
  writes the suite durations. Any other run writes its branch's durations.
  The start step reads the suite durations and lays the branch's over them,
  so a new branch still gets weights.
- **Failures are tracked per file.** A file joins its branch's failed set
  when it fails and leaves when it passes. A file that did not run, because
  the run was cancelled or stopped, stays as it was. When two runs of one
  branch overlap, an older run that finishes last can put a fixed file
  back. That file is then run first once more, which is accepted.
- **Stale entries are harmless.** Weights of deleted or renamed files stay
  in the suite durations. They are small, never read, and not yet pruned.
- **Keyed by file path.** The store holds paths as the lane sends them,
  which keeps the data easy to read and debug. Hashing paths for privacy is
  not built: the store belongs to the people who own the file names.

### Known gap: new files after a merge

A branch's durations stay in the branch's own data. They are not copied to
the suite durations when the branch is merged.

- **What happens.** The first main-branch run after the merge does not know
  the new files. It gives them the default weight, runs them, and writes
  their real durations. From the second run on they are planned normally.
- **Why it is left open.** A typical merge adds a few files out of
  thousands, the default puts them in the middle of the list, and pulling
  absorbs the error. It could show after a merge that adds many slow test
  files at once.
- **The same goes for a file a branch made slower.** After the merge its
  suite weight takes three or four main-branch runs to catch up, because of
  the smoothing.
- **The fix, not built.** A third set of durations, for files seen on any
  branch that the suite durations do not have yet. Every branch run writes
  to it, the start step reads it before falling back to the default, and an
  entry is removed once the suite durations have the file. It needs no
  knowledge of merges and only ever holds new files.

### The first run and the setup task

A suite with no history still runs. Every file gets the 1 s default, so
batches are cut by file count in hash order, and pulling corrects what the
weights get wrong: a batch that turns out heavy just takes longer while the
other lanes keep claiming. That run writes its durations, so the second run
is cut from real ones.

The weak spot of a blind run is its end. The last batches are five files of
unknown length, which can be 2 s or 2 min. A setup task removes the blind
run for teams that want that.

`mix deadheat.setup` does three things:

1. **Checks the configuration.** The store is reachable, the credential
   works and the suite name is set.
2. **Seeds the durations with a recording run.** It runs the suite once the
   ordinary way, without pulling, with Deadheat's formatter attached, and
   writes the duration of each file to the store.
3. **Prints what to add to the CI workflow.** Fetching the program, the
   start step, the lane command and the end step.

Notes:

- **Setup is optional.** Skipping it gives the blind first run.
- **A recording from a developer's machine is good enough.** The hardware
  differs from CI, but the cut only needs the relative sizes, and CI runs
  soon replace the seed.
- **Importing existing reports is not built.** Reading a JUnit XML report
  would seed without running the suite, but it is a second code path and
  the file path field differs between report writers. It waits until
  someone needs it.

## What it is and what exists

Deadheat is meant to be something a team adds and runs for itself: a
package on Hex, a program to download and a Redis. Publishing it as open
source is likely and not decided. A hosted service is not planned.

| Part | What it is |
| --- | --- |
| Program | `deadheat start` and `deadheat check`, in Rust. Holds the planner |
| Planner | Files and weights in, plan out. Runs in the start step |
| Store | The interface to Redis and the scripts behind each operation. A local file store for trying things on one machine |
| Runner adapter | Feeds claimed batches into a live test process. ExUnit first |
| Mix tasks | The lane run, the gate and setup |

How it differs from what exists:

| Option | How it splits | Notes |
| --- | --- | --- |
| Static timing splits | A fixed plan from past timings | Cannot adapt to machine speed at run time |
| Shopify ci-queue | An open-source queue in Redis that workers pull from. A dead worker's tests go back into the queue | Ruby and Python. Proven at Shopify's scale |
| Knapsack Pro Queue Mode | A hosted queue. The server holds the plan and the file list | Paid. Clients for Ruby and JavaScript runners, an API for others |
| Buildkite Test Engine | Splits from historical timings | Tied to Buildkite. Whether it rebalances during a run is not confirmed |
| Deadheat | A queue in Redis that lanes pull from, cut by recorded time into shrinking batches, known failures first | ExUnit, which none of the above covers. No reports over time |

This comparison comes from the products' public documentation, not from
using them. RWX's ABQ is another queue-based runner and has not been looked
at closely.

The mechanism is not new. What Deadheat adds is the ExUnit adapter, which is
the hard part, and the use of timing history in the cut.

## Risks

- The benefit is not measured yet. The figures above describe the problem.
- Only async files are pulled at first. The gain shrinks by whatever share
  of a suite's time is sync or grouped.
- The ExUnit adapter leans on runner internals that can change between Elixir
  versions, and needs its own Mix task in place of `mix test`.
- Test runners differ, and some may not accept work mid-run.
- It sits in a team's critical CI path. The fallback rule has to be
  unambiguous and the store has to be dependable.
- A lane's store credential is usable by pull-request code (see Trust).
- The program and the library are two codebases that must agree on the
  store's data layout.
- A lane runs what the plan names. If a lane checked out a different commit
  than the start step, a test file only it has is never run. Checking out
  the run's own commit everywhere prevents this.

## Open questions

- Which divisor and floor give the smallest finish gap on real timing data.
- Whether batches built from weights that are a few days stale still balance.
  The shrinking tail should absorb the error; this needs a replay to confirm.
- Whether sync files and async groups need pulling at all.
- Whether each CI system keeps the start step's outputs when only failed
  jobs are rerun.
- Whether a suite's `after_suite` callbacks tolerate a further run in the
  same VM.
- How large the backlog of unstarted modules should be.
- The gate's time limit.
- Whether stopping on a repeat failure is right as the default, and whether
  clearing a stop on a restart is what teams expect.
- Whether planning a file with no recorded kind as async is good enough on
  a first run, where every file is unknown.
- How long a run's plan and state are kept, against the memory they take.
- Whether the static fallback should use durations saved in the CI cache,
  to be more even than a split by file count.

## Milestones

1. Planner, file store and an ExUnit puller, tried locally on a real suite.
2. The Redis store and the program, with the start step and the end step.
   The planner moves into the program. Weights are loaded into the store
   once from the existing weights file.
3. Wired into a real workflow, measuring the gap between the fastest and the
   slowest lane against the numbers above.
4. History in the store, so no weights file lives in the repository.
   Failures first, with the stop rule and the gate. The setup task with
   its recording run.
5. Leases and re-claiming batches from lost lanes, so lanes can run on
   preemptible machines.
6. Adapters for other test runners.
