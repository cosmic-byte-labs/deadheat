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
| Counter | The shared store. It hands out batch numbers atomically and records who holds each one |
| Setup step | One CI job that runs before the lanes. It fixes everything the lanes must agree on |
| Run key | The counter's key for one run. The setup step makes it, and it stays the same when a lane is retried |
| Snapshot | The durations and failed files a run plans from, fixed by the setup step |
| Claim | One atomic request for work. The number returned is the batch to run |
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

Every lane builds the same batch list from the same inputs. The plan is never
shared. The shared state is small: per run, the next batch number and who
holds each batch. A lane that has capacity asks for a number and runs that
batch from its own copy of the list. A fast lane comes back for more sooner
than a slow one, so the work divides itself according to how fast each
machine really is.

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

1. Give every file a weight. A file with no recorded weight gets the median
   of the known ones, or 1 s when no weight is known at all.
2. Sort longest-first, with the path as tie-break so the order is total.
   Paths are relative to the project root, use forward slashes and compare
   byte by byte. Files that failed last time go ahead of all others (see
   Failures first).
3. Walk down the list. A batch takes the next file while the file still fits
   under its target. A batch always takes at least one file, so a file larger
   than the target forms a batch on its own.

Sorting longest-first does two jobs. The big, indivisible files start early,
while there is time to absorb them, and the smallest files land in the final
small batches, where they fit naturally.

### Failures first

A developer who has pushed a fix wants to know one thing first: is the
failure gone? The order of the batch list can answer that early, at almost no
cost to balance.

- The planner takes one more input: the files that failed in the last
  finished run on the same branch.
- Those files go to the front of the list, longest-first among themselves.
  The rest follow, longest-first as before. The cut does not change.
- The known failures therefore land in the first batches and start within
  seconds of the first claim, not wherever their weight would have put them.
- The failed set is an input like the weights. It comes from the same
  snapshot (see Timings), so every lane sees the same set.
- With no history the set is empty and the order is the usual one. This
  covers a new branch and storage that cannot be reached. Nothing depends on
  the failed set for correctness.

Longest-first still holds inside each of the two groups. The large files of
the second group start later than they otherwise would, but still long before
the small batches at the end.

In the first version this covers pulled files only. A sync or grouped file
that failed stays in its lane's static share and is not moved forward.

### Files are not split

A file is the smallest unit, so one very slow file sets a floor on the finish
gap. Knapsack Pro splits slow RSpec files by individual test, and its server
does the splitting. Here every lane would have to list a file's tests
identically on its own, and ExUnit only knows a file's tests once it has
compiled it. Splitting by test is therefore parked, not planned.

### Nothing is computed at claim time

"1/20 of the remaining work" depends only on how much work is left, not on
which lane asks. So the whole sequence is known before any test runs. That is
what lets every lane compute the list locally, and keeps the plan out of the
shared state.

### The list hash

The planner also returns a hash of the batch list. Every claim carries the
hash and the length of the list. The first claim of a run records both, and
the counter refuses any later call that sends different ones.

So a lane that somehow built a different list (a different snapshot, a
different checkout) fails at its first claim, before it runs anything. It
cannot run the wrong files against the shared counter, and it cannot go off
and run the suite alone on a counter of its own.

## The counter

The counter does not know the plan. It knows a run key, hands out batch
numbers, and records who holds each one and whether it is done. It began as
one integer; leases and done markers make it a small coordinator, but it
still never sees a file.

| Operation | What it does |
| --- | --- |
| Claim | Hands out one batch number and records the lane that holds it. Answers with a batch number, "wait" or "finished" |
| Renew | Extends the leases of the batches a lane holds |
| Release | Gives back a lane's unfinished batches at once |
| Done | Marks a batch as finished, with pass or fail |
| Held | The batches one lane holds and their markers, for replay |
| Status | Which batches are held, done and missing |

A claim is answered in this order:

1. An orphaned batch, when there is one (see Lost lanes).
2. Otherwise the next batch that has never been handed out.
3. Otherwise "wait" when some batch is not done yet, with the numbers of
   those batches and how long to wait before asking again.
4. Otherwise "finished".

Renew, release and done only act on batches the calling lane holds, or for
done has held. A lane that lost a batch to another lane cannot release or
renew it.

### The run key and the setup step

One job runs before the lanes: the setup step. It fixes what every lane must
agree on and passes it to them as job outputs.

- **Pull or static.** It checks that the counter can be reached (see Failure
  handling).
- **The run key.** The CI run's ID plus the attempt in which the setup step
  itself ran.
- **The snapshot version.** See Timings.

The run key must survive a retry of a single lane, and must change when the
whole run is started again. Building it in the setup step gives both: when
only failed jobs are rerun, the setup step does not run again and its outputs
are reused; when everything is rerun, it runs again and makes a new key. This
is how GitHub Actions behaves, and it has to be confirmed for each CI system.

An earlier draft put the lane's own attempt number into the key. A retried
lane then landed on an empty counter and found none of its claims. Knapsack
Pro documents the same rule from the other side: its queue ID must be the
same for all nodes and their retries.

### Where the counter lives

For a local trial the counter is a directory on one machine, atomic across OS
processes. Real CI lanes are separate machines, so they need a store they can
all reach.

The working choice is a server of our own: Elixir, Phoenix and Postgres. Two
things decide it. Deadheat is meant to be offered as a hosted product, which
needs a server anyway. And leases need a store that knows the time and can
move a batch from one lane to another atomically, which the simpler stores
cannot do. Atomicity lives in the database, one statement per claim, not in a
process per run: a process is only atomic on one node and forgets its state
on restart.

The options considered:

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
by the pull request. The design has to keep that harmless.

- **Tokens are bound to one run.** A lane's token works for one run key only.
  Pull-request code can then only disturb its own run, which it controls
  anyway: it could as easily delete its own tests.
- **Why a project-wide token is not enough.** With one, pull-request code
  could claim a batch in another run and mark it done. Those files would
  never run and the completeness check would still pass.
- **How a lane gets its token.** On GitHub Actions the job can prove which
  run it belongs to with the OIDC token GitHub issues it, and trade that for
  a run token. This also means a customer creates no secret. Whether it works
  for pull requests from forks is open.
- **What the counter holds.** Batch numbers, lane names, and one pass or fail
  per batch. Never code or file names.
- **Leases.** A token that holds a lease without running the batch stalls its
  own run's lanes until their wait limit (see Lost lanes), and the
  completeness check then fails the run.

## The runner adapter

The adapter sits between the counter and the test runner. It claims batches,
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
- When a claim answers "wait" or "finished", the lane signals that loading is
  finished and the runner moves on to the work that does not stream.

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

These lean on runner internals. They must be checked again for each Elixir
version, not assumed.

**Sync modules and async groups do not stream.** ExUnit runs them only after
loading is finished. Two ways to handle them:

- Plan them statically, as today. Simplest, but their imbalance stays.
- Pull them too, after the async phase, as successive runs in the same VM.
  Sync work runs one file at a time anyway, so the cost is only the per-run
  overhead.

The first version pulls plain async files only and plans the rest statically.
Sync pulling is added only if measurement shows the sync phase is where the
remaining gap is, or when lanes have to be fully disposable (see Lost lanes).

### Other runners

Each runner needs its own way to accept work mid-run: a scheduler for
pytest-xdist, a custom runner for Jest, a queue loop for RSpec. This is most
of the work of supporting a new language, and some runners may not allow it
without forking them.

## Failure handling

- **Completeness.** Every batch is marked done. A final step asks for the
  status and fails the run if any batch is missing, naming it. A lane that
  died holding a batch shows up as held but not done.
- **A lane's own exit code judges its tests.** A lane fails when any test it
  ran failed. The pass or fail on a done marker never turns a red run green;
  it only saves work on a retry.
- **Replay.** A batch belongs to a lane, not to a machine: a restarted lane
  lands on a new VM. It asks which batches it holds and reruns those that are
  not marked passed, renewing their leases and marking them done like any
  other lane. It reruns its whole static share, which has no markers. If the
  run is still going it then claims new work as usual.
- **Counter unreachable at the start.** The whole run uses a static split.
  The setup step decides this once per run, because lanes that each chose
  their own fallback would skip files or run them twice. Knapsack Pro lets
  each node fall back on its own and has to switch that off for retried
  nodes, for this reason.
- **Counter lost mid-run.** The lane retries the call a few times with
  growing pauses, then fails loudly. It does not switch splits.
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
  the pause the counter gave it, until the answer is "finished". A batch
  orphaned late then still finds a taker. In a healthy run the wait is the
  finish gap, a few seconds. When a lane dies near the end, the lease time
  comes on top.
- **The wait has a limit.** A waiting lane gives up after a fixed time,
  by default 10 minutes, and exits with the result of its own tests. The
  completeness check then fails the run and names the batch. The limit is
  not derived from predicted batch times: the last batches are predicted at
  5 s, less than one lease.
- **Release on notice.** Providers usually warn a machine shortly before
  they take it. A lane that gets the signal releases its unfinished batches
  at once, so nobody waits for the lease to run out.
- **Double runs are harmless.** A lane presumed dead may only be slow or cut
  off, and may finish a batch that another lane has taken. The first done
  marker wins and the second is ignored, together with its timings. Each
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

- **Statically planned files.** Sync modules and async groups are in no
  batch in the first version, so no other lane can take them over. The static
  share of a lost lane still needs that lane to be restarted. Fully
  disposable lanes need sync work to be pulled too.
- **The lost job itself.** Re-claiming finishes the test work, but the lost
  lane's CI job has still failed. Some CI systems retry a lost job by
  themselves, others need a manual rerun. The restarted lane finds its
  finished batches marked passed and its unfinished ones taken over, so it
  only reruns its static share.

## Timings

The weights have to come from somewhere, and a file committed to the
repository goes stale and is awkward to refresh.

- Durations are the only input that is not in the source. Whether a file is
  async, sync or grouped can be read from the file itself, and that
  classification was where most of the staleness came from.
- Rebuilding weights from two recent runs took 47 s, almost all of it
  downloading.
- The direction is for lanes to report per-file durations after each batch,
  and for the planner to fetch a snapshot, so no weights file lives in the
  repository.
- Lanes report which files failed in the same call.

What a snapshot holds:

- **Durations for the whole suite.** They come from runs on trusted
  branches, by default the main branch, overlaid with the last run of the
  run's own branch. A new branch therefore still gets durations.
- **The failed set of the run's own branch.** It comes from the last run on
  that branch in which every batch was done. A cancelled or incomplete run
  does not replace it.

Rules that keep it safe and consistent:

- **One snapshot per run.** The setup step fixes the version and every lane
  plans from it, including a lane retried hours later. Snapshots never change
  and are kept at least as long as the CI system allows retries.
- **A pull request cannot poison the suite.** Its reports only ever feed its
  own branch. The server takes the branch from the run token, not from what
  the lane says.
- **No file names on the server.** History is keyed by a keyed hash of each
  path, made with a salt the customer holds. The lane maps hashes back to its
  own files. Knapsack Pro offers the same as an option; here it costs less,
  because the server never needs the file list.

## As a product

Nothing above is specific to one codebase. The parts:

| Part | What it is |
| --- | --- |
| Server | The per-run counter, leases, done markers and timing storage. Hosted, or self-hosted as a container |
| Planner | One specification with shared test vectors, implemented per language. All lanes of a run use the same adapter, so languages never have to cut identical batches |
| Runner adapters | One per test framework. ExUnit first |
| CI integration | Thin wrappers for the CI systems: environment, credentials and the completeness gate |

A possible server API:

| Endpoint | Purpose |
| --- | --- |
| `POST /runs/{run_key}/claim` | Returns a batch number, wait or finished |
| `POST /runs/{run_key}/renew` | Extends the leases of a lane's batches |
| `POST /runs/{run_key}/release` | Gives back a lane's unfinished batches |
| `POST /runs/{run_key}/done` | Marks a batch complete, with pass or fail |
| `GET /runs/{run_key}/lanes/{lane}` | The batches a lane holds and their markers, for replay |
| `GET /runs/{run_key}/status` | Total, held, done and missing |
| `GET /suites/{suite}/snapshots/{version}` | The durations and failed files a run plans from |
| `POST /runs/{run_key}/timings` | Per-file durations and failures from one batch |

Every path is scoped to the project the token belongs to, so run keys of
different customers cannot collide. The API needs a version before a second
adapter depends on it.

How it differs from what exists:

| Option | How it splits | Gap |
| --- | --- | --- |
| Knapsack Pro Queue Mode | A hosted queue. The server holds the plan and the file list | Clients for Ruby and JavaScript runners, an API for others. File names are on their server unless encryption is switched on. A lost node's work waits for that node to be retried |
| Buildkite Test Engine | Splits from historical timings | Tied to Buildkite. Whether it rebalances during a run is not confirmed |
| Shopify ci-queue | An open-source queue in Redis. A dead worker's tests go back into the queue | Ruby and Python. The team runs Redis itself |
| Static timing splits | A fixed plan from past timings | Cannot adapt to machine speed at run time |
| Deadheat | The plan is computed in the lane. The server hands out batch numbers | Any runner, no file names on the server, cheap to operate, self-hostable |

This comparison comes from the products' public documentation, not from
using them. RWX's ABQ is another queue-based runner and has not been looked
at closely.

The counter costs almost nothing to run. The value is in the adapters, the
timing history and what it shows: the slowest files, flaky lanes and imbalance
over time. Because the server only holds hashes, any view that names a file
has to resolve the name on the customer's side.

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
- Whether sync files and async groups need pulling at all.
- Whether the planner should be a shared native core, or one specification
  ported per language. It is Elixir for now.
- Whether run tokens through OIDC work for pull requests from forks, and
  what replaces them where they do not.
- Whether each CI system keeps the setup step's outputs when only failed
  jobs are rerun.
- How a dashboard resolves hashed paths back to file names.
- Whether a suite's `after_suite` callbacks tolerate a further run in the
  same VM.
- How large the backlog of unstarted modules should be.

## Milestones

1. Planner, file counter and an ExUnit puller, tried locally on a real suite.
2. A shared counter that separate CI machines can reach.
3. Wired into a real workflow, measuring the gap between the fastest and the
   slowest lane against the numbers above.
4. Timing and failure storage, so no weights file lives in the repository
   and known failures run first.
5. Re-claiming batches from lost lanes, so lanes can run on preemptible
   machines.
6. Adapters for other test runners.
