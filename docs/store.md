# Store layout, version 1

This is the contract between the two halves of Deadheat:

- the `deadheat` program (Rust), which plans a run and checks it;
- the Elixir library, which runs inside each test lane.

They share nothing but the data described here. Change this file and the
layout version together.

## Proof-of-concept scope

Built: the planner, `deadheat start`, `deadheat check`, the lane run on
ExUnit with pulled async files and fixed shares, durations and failures
written back, long sync files split by test, failures first, replay on a
lane that is run again, the static fallback.

Not built yet: leases and re-claiming from lost lanes, the stop rule, the
gate, the setup task, Redis Cluster testing.

## Names

| Name | Rule |
| --- | --- |
| Suite | `[A-Za-z0-9_.-]+`. Default `default` |
| Run ID, attempt | `[A-Za-z0-9_.-]+` |
| Run key | `<suite>:<run id>:<attempt>` |
| Lane | An integer from 1 to the number of lanes, as a decimal string |
| Path | A test file path relative to the project root, with forward slashes and no leading `./` |
| Branch | Any string |

All durations are whole milliseconds, stored as decimal strings.

## History keys

`S` stands for `deadheat:{<suite>}`.

| Key | Type | Content | Lifetime |
| --- | --- | --- | --- |
| `S:durations` | Hash | path → ms. Written by runs on the trusted branch | None |
| `S:kinds` | Hash | path → `async`, `sync` or `grouped`. Written by every run | None |
| `S:branch:<branch>:durations` | Hash | path → ms. Written by runs on any other branch | 14 days, reset on each write |
| `S:branch:<branch>:failed` | Set | paths that failed when this branch last ran them whole | 14 days, reset on each write |
| `S:tests:<path>` | Hash | test → ms, for a long sync file. Written by runs on the trusted branch | None |
| `S:lane_ms` | String | JSON array with the time of each lane of one run, in ms and in no order: `[41000,43500]`. Written by every run in which all lanes ran all their work to the end, also with failed tests | None |
| `S:branch:<branch>:tests:<path>` | Hash | test → ms, for a long sync file. Written by runs on any other branch | 14 days, reset on each write |

A lane on the trusted branch writes `S:durations` and `S:tests:<path>` (see
"Record durations" for what counts). Any other lane writes the keys of its branch
instead. Both write `S:kinds`, `S:lane_ms` and their own branch's failed set.

A file's kind is `grouped` when any of its modules is async with a group,
otherwise `sync` when any of its modules is not async, otherwise `async`.

A sync file is long when its tests together take more than `split_ms` (see
`R:meta`). The time of `setup_all` does not count, as splitting does not divide it.

A test is named by its module and ExUnit's name for it, which includes the
`describe` block, with a space between: `MyApp.UserTest test create/1 saves`. The
name survives edits elsewhere in the file. A test that is renamed is a new test, and
so is a doctest whose number changes. A test of a parameterized module has one name
and one duration, the sum over all sets of parameters.

## Run keys

`R` stands for `deadheat:{<run key>}`. Every run key lives 7 days
(604800 seconds).

| Key | Type | Content | Written by |
| --- | --- | --- | --- |
| `R:meta` | Hash | `layout` = `1`, `suite`, `branch`, `lanes`, `batches` (count), `files` (count), `files_sha256`, `split_ms`, `created` (Unix seconds) | start |
| `R:plan` | List | One JSON batch per element, in claim order. Index 0 is claimed first | start |
| `R:shares` | Hash | lane → JSON share. One field per lane, also when the share is empty | start |
| `R:next` | String | Index of the next batch to hand out. Starts at `0` | start, claim |
| `R:holders` | Hash | batch index → lane that claimed it, and `claim:<id>` → index of the batch that this claim was given | claim |
| `R:done` | Hash | `b<index>` or `s<lane>` → `passed` or `failed` | done |
| `R:lane_ms` | Hash | lane → ms that it ran | lanes, see "Record lane times" |

A batch is `{"files":["test/a_test.exs"],"predicted_ms":5000,"failed_first":false}`.
A share is `{"files":["test/b_test.exs"],"predicted_ms":1200}`.
`files` is always an array, possibly empty for a share, never empty for a
batch. `predicted_ms` is the sum of the weights of the files and pieces (see "The
planner"), so it includes 100 ms for loading each of them. The lanes work out
from it when to stop claiming (see "Level lanes").

`split_ms` is 30000. It is not a setting. The lanes read it from the run, so that they
agree with the planner on which files are long. Only long files can be split, and with
splitting off the lanes still record their tests, so that the next run with splitting on
can use them.

### Pieces

A piece is the part of a split file that one lane runs. A share that has pieces
lists them in `pieces`, which start leaves out when there are none:

```json
{"files":[],"pieces":[{"file":"test/long_test.exs","tests":["LongTest test a"],"owner":true}],"predicted_ms":20100}
```

A split file has pieces in two or more shares, at most one in each, and is in no
`files`. No test is in two pieces. Exactly one piece of each file has `owner` true.

- The owner's lane runs all tests of the file but those that the other pieces name.
- The lane of any other piece runs the tests that the piece names and no others.

So a test that the plan does not know, because it is new, renamed or was excluded
before, runs once, with the owner. A planned test that the file no longer has is
ignored.

A lane takes the tests of the other lanes out of the modules while these compile, so
ExUnit does not see them (`Deadheat.Lane.Piece` says how). They are not in its
counts, not even as excluded, and `--include` does not bring them back.

Splitting a file has a price:

- `setup_all` runs on every lane that has a test of the module.
- Tests that depend on other tests of their file can break, as those may run on
  another lane.

So a file is split only when it is longer than the lanes are going to run (see "The
planner"). Where the price still matters, turn splitting off: `deadheat start
--split-tests off`, or `DEADHEAT_SPLIT_TESTS=off`. The setting holds for all files of the
run. With `off` the plan has no pieces, and as the lanes follow the plan, they need no
setting of their own.

### Start

`deadheat start` writes `R:meta`, `R:plan`, `R:shares` and `R:next` in one
`MULTI`/`EXEC` and sets their lifetimes. The same transaction first deletes
all seven run keys, so nothing left under the run key survives.

`files_sha256` is the lowercase hex SHA-256 of the run's paths, sorted
bytewise and each followed by a newline. If `R:meta` already exists, start
writes nothing. When the existing `layout`, `suite`, `branch`, `lanes` and
`files_sha256` equal its own, it reports the existing run as mode `pull`:
starting twice with one run key is harmless. `--split-tests` is not compared: the plan
that was written first stands. When any differs, two
different jobs are using one run key, and start fails and says to give each
its own suite name.

Start fails when the run has no test files, when a pattern matches no
file, and when a listed file does not exist. Patterns follow Elixir's
`Path.wildcard/1`, including `{a,b}`.

### Claim

`KEYS` = `R:plan`, `R:next`, `R:holders`. `ARGV` = lane, lifetime in
seconds, limit, claim. The limit is the `batches` count from `R:meta`, or less for
a lane with a heavier share than others (see "Level lanes"). Answers
`{"finished"}`, `{"batch", index, json}` or `{"gone"}`.

The claim is `claim:` and a random ID, new for each claim and the same when
a claim is sent again. The same claim always gets the same batch. A lane that
is run again makes new claims, which never give it a batch that it held before.
It finds those in `R:holders` (see "Run a lane again").

```lua
local next = redis.call('GET', KEYS[2])
if not next then return {'gone'} end
local held = redis.call('HGET', KEYS[3], ARGV[4])
local i = tonumber(held or next)
if i >= tonumber(ARGV[3]) then return {'finished'} end
local batch = redis.call('LINDEX', KEYS[1], i)
if not batch then return {'gone'} end
if not held then
  redis.call('INCR', KEYS[2])
  redis.call('HSET', KEYS[3], tostring(i), ARGV[1], ARGV[4], tostring(i))
  redis.call('EXPIRE', KEYS[3], ARGV[2])
end
return {'batch', tostring(i), batch}
```

`finished` means that no batch below the limit is left.

`gone` means the store has lost part of the run (a restart without saved
data, an eviction, an expiry): the lane fails and says so. Without this a
lost counter would hand every batch out a second time, and a lost plan
would read as a finished run.

Before its first claim a lane reads `R:meta`. A missing key means the run
has expired or never started: the lane fails and says so. A `layout` other
than `1` also fails the lane, with a message to update.

### Level lanes

Fixed shares cannot be pulled, and one long file can make a share much heavier than
the others: a sync file that is not split because it is shorter than the lanes run, because
too little is recorded yet or because splitting is off, a sync file with one long test,
or a grouped file. The lane that
has it takes less from the queue instead. Before its first claim each lane reads all of
`R:shares` and the `predicted_ms` of all batches and works out a limit:

- `behind` = the sum, over all lanes, of `max(0, own share - that lane's share)`;
- `limit` = the first batch index from which the rest of the plan is predicted
  to take at most `max_cases * behind`, or `batches` when there is none.

It runs a share one file after another but `max_cases` files of batches at a
time (ExUnit's setting), so a second of the share weighs as much as
`max_cases` seconds of batches.

Take shares of 231, 65, 65 and 65 seconds and a `max_cases` of 4. Three lanes
have 166 seconds to fill, with 3 x 166 x 4 = 1992 seconds of files. Lane 1
stops claiming when no more than that is left, and runs its share for 231
seconds. The others take 166 seconds for the rest of the queue and 65 for their
shares.

A lane claims with its limit until the answer is `finished`, runs its share and
ends. It does not come back for the batches it left, however slow the others are.

The lane with the lightest share never stops early, and nor does any lane when
all shares weigh the same, as on a first run where no kinds are known. So every
batch is claimed as long as one lane without a limit gets to the end of the queue.
When none does, because it died, never started or was left out on purpose, the
batches that the heavier lanes left stay unclaimed and `deadheat check` fails.

Running a lane without a limit again, with the same run key, then claims them.
Running a heavier lane again does not: its limit is the same as before, also when
its share has passed and is skipped. A batch that a dead lane had already claimed
runs when that lane is run again. No other lane takes it over, as leases are not
built.

Lanes are expected to have the same number of cores. The planner deals sync files and
async groups equally over the lanes, and the limit takes `max_cases` to be the same on
all of them. With lanes of different sizes everything still runs and is checked, but
the lanes end further apart, and a bigger lane loses more to its share of sync work.
Pulling evens out lanes of the same size that are merely slower or faster.

What the rule does not see: lanes of different speed or `max_cases`, async
groups that run at the same time (the share is then lighter than predicted),
`setup_all` and new tests of split files (the share is then heavier),
and sync files that are pulled because their kind is unknown.

### Run a lane again

A lane can be run again with the same run key, as GitHub's "Re-run failed jobs"
does: the start job is not run again, and its outputs stay the same. One rule says
what the lane then repeats:

> A batch or fixed share that belongs to the lane runs if and only if it is not
> `passed` in `R:done`.

The batches of a lane are those that `R:holders` names it for. Before its first claim
a lane reads `R:holders` and `R:done`. Then it

1. loads its fixed share, unless `s<lane>` is `passed`;
2. loads its batches that are `failed` or have no marker, in claim order and each
   when it would otherwise claim another;
3. claims on with its limit. After an attempt that got to its end this lane finds
   nothing left to claim. One that died may have left batches.

A lane that runs for the first time holds nothing and starts with 3 after its share.

A unit is repeated whole: all files of a batch, and all files and pieces of a share.
When it passes, its history is written as after a first pass, so its files leave
the branch's failed set. What passed before is not loaded, and its marker and
history stay as they are. The `after_suite` callbacks run once more, at the end. A lane
that is run again records no time (see "Record lane times").

Nothing keeps two attempts of one lane from running at the same time. Both then run
the same batches, and the first to pass one marks it.

### Done

`KEYS` = `R:holders`, `R:done`. `ARGV` = id (`b<index>` or `s<lane>`),
lane, `passed` or `failed`, lifetime in seconds. Answers `1` when applied
and `0` when refused.

```lua
local id = ARGV[1]
if string.sub(id, 1, 1) == 'b' then
  if redis.call('HGET', KEYS[1], string.sub(id, 2)) ~= ARGV[2] then return 0 end
else
  if string.sub(id, 2) ~= ARGV[2] then return 0 end
end
if redis.call('HGET', KEYS[2], id) == 'passed' then return 0 end
redis.call('HSET', KEYS[2], id, ARGV[3])
redis.call('EXPIRE', KEYS[2], ARGV[4])
return 1
```

Only the lane that holds a batch can finish it, and only a share's own
lane can finish the share. A passed marker never changes. A lane whose
done was refused does not write that batch's history.

A batch is done when every test module that its files registered with
ExUnit has finished. A file without a test module is done with a duration
of 0. One whose modules all have `register: false` is done without a
duration.

A lane sends a command again when the connection was lost, for up to 10
seconds. A claim whose answer was lost then gets the same batch again.

A lane marks its share done after the run, also when the share is empty. By
then the outcome and the history of everything it ran are stored, and only
then does it run the project's `ExUnit.after_suite` callbacks:

1. when all its tests have ended it marks the share `failed`, whatever its
   tests did, and writes the history of the share's files as they came out;
2. it runs the callbacks;
3. when all of them have returned and the share passed, it marks it `passed`.

A callback that raises, throws, exits or halts the VM ends the lane between 1
and 3. The share is then `failed`, not missing, so the check fails and does not
report finished work as not done. The marker does not tell this from a failed
test; the log of the lane does. The files that passed are not added to the
branch's failed set, and their durations count.

When a test module of the lane never finished, because its process was killed,
the lane leaves the module's batch or share unmarked and fails. The callbacks
still run, but step 3 is left out: a share that passed itself stays `failed`.

### Record durations

One call per hash of durations or tests. `KEYS` = the hash. `ARGV` = lifetime in
seconds (`0` for none), then path or test and ms in pairs. The stored value moves
a third of the way towards each new measurement, which damps the noise
between runs. A measurement of less than half or more than double the stored
value replaces it, so that a file that was fixed is planned right in the next
run: 278 seconds stored and 8 measured gives 8, not 188.

A single disturbed run can therefore put an outlier into the history. Plans
are then wrong for that file until the next run that writes the same hash,
whose measurement normally replaces the outlier again. Moving by thirds would
spread the same error over many runs. Failed files, among them those with a
test that timed out, write no duration.

```lua
for i = 2, #ARGV, 2 do
  local old = tonumber(redis.call('HGET', KEYS[1], ARGV[i]))
  local m = tonumber(ARGV[i + 1])
  local new = m
  if old and m * 2 >= old and m <= old * 2 then
    new = math.floor(old + (m - old) / 3 + 0.5)
  end
  redis.call('HSET', KEYS[1], ARGV[i], tostring(new))
end
if tonumber(ARGV[1]) > 0 then redis.call('EXPIRE', KEYS[1], ARGV[1]) end
return (#ARGV - 1) / 2
```

After each batch or share that it finished, a lane writes, for every file
in it:

- its duration, only when the file passed;
- its kind, when the file defined at least one module;
- its place in the branch's failed set: added when it failed, removed when
  it passed;
- for a sync file that passed, its tests hash. When the file is long, the durations of
  its tests are recorded and tests that did not run are removed. When it is not, the
  hash is deleted, so the next run does not split the file.

A lane that had a piece of a file does not know how long the whole file took or
whether all of it passed. For such a file it writes only:

- the durations of the tests it ran, when all of them passed. Tests that the piece
  names but that did not run are removed from the tests hash;
- the file's kind.

The file's own duration stays as its last whole run left it, and the planner uses the
sum of the tests instead. Its place in the failed set stays too, which matters only
for files that are pulled.

What is recorded about tests has two limits:

- A test that is deleted on a branch stays in that branch's plans, ignored but still
  weighed, until the file passes without it on the trusted branch. A branch removes
  tests only from its own hash, and the planner adds those of the suite's hash.
- When a file stops being sync, its tests hashes stay in the store unused: that of a
  branch until it expires, that of the suite for good. Lanes delete them only for sync
  files, and the planner reads them only for those.

A file's duration is the time from `module_started` to `module_finished`,
summed over the modules it defined. A file has failed when one of its
modules has failed or one of its tests is failed or invalid.

### Record lane times

A lane's time runs from when it starts to load its first test file to when its last
test has ended. Compiling the project and the `after_suite` callbacks that it holds
back are not in it.

After the history of its share, and before the callbacks, a lane records its time.
`KEYS` = `R:lane_ms`. `ARGV` = lane, ms, lifetime in seconds. Answers the times of
all lanes that have recorded one.

```lua
redis.call('HSET', KEYS[1], ARGV[1], ARGV[2])
redis.call('EXPIRE', KEYS[1], ARGV[3])
return redis.call('HVALS', KEYS[1])
```

When the answer has as many times as the run has lanes, the lane sets `S:lane_ms` to
them. That replaces the whole value, so it never mixes two runs, holds no lane that a
later run does not have, and its length is the number of lanes of its run.

A lane records no time when that would say too little:

- when it did not get to the end of its tests, because it died or because a test
  module never finished;
- when it is run again, which it is when `R:holders` names it for a batch or `R:done`
  has its share, passed or failed. It then runs only what had not passed. A lane that
  died before it had claimed or finished anything does all its work when it is run
  again, and records its time.

The time of an earlier attempt that got to the end of its tests stays and counts. A run
in which a lane has recorded none leaves `S:lane_ms` as it was.

Failed tests do not keep a lane from recording its time, or a suite with one unreliable
test would never have any. They do not end the suite early: a lane sets ExUnit's
`max_failures` to `infinity`, whatever the project says. A `setup_all` that fails does
take the tests of its module along, so the time of that lane is too short. The median
hides one such lane, and the next run replaces the times.

The times are the suite's, whatever the branch. They follow from the size of the suite
and the machines, which branches share, and are replaced whole by the next run. A wrong
one only decides whether a file is split, never which tests run.

### Check

`deadheat check` reads `R:meta`, `R:plan`, `R:shares`, `R:holders` and
`R:done`. It passes when `b0` to `b<batches-1>` and `s1` to `s<lanes>` are
all `passed` in `R:done`. Otherwise it fails and names what is missing or
failed, with its files and the lane that holds it, if any. A piece is named by its
file. A batch that no lane
holds was left to a lane that did not finish (see "Level lanes").

A `failed` batch or share fails the check until its lane is run again and it
passes: only then does `passed` replace `failed` (see "Run a lane again"). So the
run turns green only when every batch and share has passed at least once, and
running just the failed lanes again is enough for that. The check must run after them.

This holds for a share that failed because of an `after_suite` callback too.
The callbacks then run again, but only after what the lane repeats: what one of them
found wrong after a batch that had passed may not show again. Run all jobs again to
be sure. And as a passed marker never changes, a callback that fails only when a lane
is run again after its share had passed fails the lane but not the check, also when
the lane repeated batches before it.

## The planner

Runs in `deadheat start`.

1. **Weights.** A file's weight is its duration plus 100 ms. The duration
   is its branch duration, else its suite duration, else the default. The
   default is the median of the durations known for this run's files, or
   1000 ms when none is known. The 100 ms stand for compiling and loading
   the file, which a recorded duration leaves out: without them, thousands
   of fast files would make one batch. For a sync file with a tests hash the
   duration is the sum of its tests.

   The tests come from the suite's hash, and those that the branch's hash has too
   from there. When the branch has no such hash but a duration of its own for the
   file, it is taken to have none: the file was not long when the branch last ran it.
2. **Kinds.** A file whose kind is `sync` or `grouped` goes to the fixed
   shares. Every other file, including one with no recorded kind, is
   pulled.
3. **Fixed shares.** A sync file whose tests add up to more than the lane time, and
   to more than `split_ms`, is replaced by its tests. The weight of a test is its duration. Sort the fixed
   files and these tests by weight, largest first, ties by path hash and then by
   the name of the test. Give each to the lane whose share is lightest so far,
   ties to the lower lane number. The first test of a file that a lane gets adds
   100 ms for loading the file. A file that is not replaced is given whole, with the
   weight from step 1.

   The lane time is the median of `S:lane_ms`, for an even number the mean of the two
   in the middle. When that run had another number of lanes, it is multiplied by the
   old number and divided by the new one. Without `S:lane_ms`, or when it cannot be
   read, and with `--split-tests off`, no file is replaced.

   A file shorter than the lane time does not make the run longer: its lane claims
   less and ends with the others (see "Level lanes"). A longer one keeps its lane
   busy after the others have ended. That lane does not raise the median as it would
   the maximum, so the file is found to be longer. The decision is one run behind.

   The tests of a file that one lane has are its piece. The lowest lane with a
   piece is the owner. When one lane has all tests of a file, it gets the whole
   file instead.
4. **Failed files.** The pulled files that are in the branch's failed set
   are cut first, in the same order as below, with the target fixed at the
   floor. Their batches have `failed_first` true. A failed path that is
   not among this run's files is ignored.
5. **The rest.** Sort by weight, largest first. Ties are broken by the
   SHA-256 of the path's UTF-8 bytes, compared byte by byte, smallest
   first. `remaining` starts as the sum of their weights. Until no file is
   left: `target = max(floor, remaining / divisor)`; the batch takes the
   next file, then keeps taking the next file while the batch's sum plus
   that file's weight is at most `target`; subtract the batch's sum from
   `remaining`.

`divisor` defaults to twice the number of lanes and `floor` to 5000 ms.

When the shares differ, `divisor` is at least the sum over all lanes of
`heaviest share - share`, divided by `floor`. A lane can stop only between two
batches (see "Level lanes"), and this makes a batch at that point take about
`floor` of its time, whatever its `max_cases`. The plan then has more batches:
in the example above the divisor is 498 / 5 = 99 instead of 8.

## The static split

Used by the lanes when the mode is `static`. It needs no store. Sort the
run's test files by the lowercase hex SHA-256 of their path. The file at
position `i`, counted from 0, belongs to lane `(i mod lanes) + 1`.

Without a store the lanes cannot learn the start step's file list, so
`mix deadheat.test` takes the same patterns and `--files-from` as
`deadheat start`, with the same rules and the same default. A workflow that
gives start a file list gives the lanes the same one.

In pull mode the plan decides what runs, but the lane still works out its
own file list and compares its SHA-256 with `files_sha256` in `R:meta`.
When they differ, start and the lane disagree about what the suite is (a
different checkout, or patterns given to one and not the other), and the
lane fails before it claims anything.

When a lane is given neither patterns nor a file list, it also compares
the default pattern's files with the files `mix test` would run in this
project (`:test_paths`, `:test_pattern`, `:test_load_filters`). When they differ, the lane fails in either mode,
names a few of the files, and says to give start and the lanes patterns or
a file list. Tests that `mix test` runs must not be left out silently.

Nothing verifies a static run: a lane job that never ran is not noticed.
`deadheat check` says so.

## Command line

```
deadheat start --lanes N [patterns...]
deadheat check
```

| Setting | Flag | Environment | Default |
| --- | --- | --- | --- |
| Store | `--redis-url` | `DEADHEAT_REDIS_URL` | none; without it the mode is `static` |
| Suite | `--suite` | `DEADHEAT_SUITE` | `default` |
| Branch | `--branch` | `DEADHEAT_BRANCH`, then `GITHUB_HEAD_REF`, then `GITHUB_REF_NAME` | required in pull mode |
| Run ID | `--run-id` | `DEADHEAT_RUN_ID`, then `GITHUB_RUN_ID` | required |
| Attempt | `--attempt` | `DEADHEAT_ATTEMPT`, then `GITHUB_RUN_ATTEMPT` | `1` |
| Lanes | `--lanes` | `DEADHEAT_LANES` | required |
| Split sync files that are longer than a lane | `--split-tests auto\|off` | `DEADHEAT_SPLIT_TESTS` | `auto` |
| File list | `--files-from FILE` (`-` for standard input, one path per line) | | the patterns, default `test/**/*_test.exs` |
| Run key (check) | `--run-key` | `DEADHEAT_RUN_KEY` | required in pull mode |
| Mode (check) | `--mode` | `DEADHEAT_MODE` | required |

`start` prints two lines to standard output, `mode=pull` or `mode=static`
and `run_key=<key>`, and appends the same lines to the file named by
`GITHUB_OUTPUT` when that is set. Everything else goes to standard error.
A store that cannot be reached gives `mode=static` and exit status 0:
no connection, or no answer. Start gives up 10 seconds after it began to
talk to the store, whatever the store does. A store that answers but
refuses (a wrong password, a read-only server, a key of the wrong type) is
a mistake in the setup, not an outage: start fails. So is a TLS connection
that fails for any reason but a lost connection or silence; see "TLS"
below. A store that answers that it is busy for now (`LOADING`, `BUSY`,
`TRYAGAIN`, `MASTERDOWN`, `CLUSTERDOWN`) counts as unreachable. `check` in
mode `static` exits 0 without contacting the store and says that nothing
was verified.

Patterns and `--files-from` together are an error. The store URL starts
with `redis://` or `valkey://`, or for TLS with `rediss://` or `valkeys://`;
unix sockets are not supported yet. The port is 6379 unless the URL names
one, with TLS too. Start, check and the lanes refuse the same URLs; the
tests of both parsers read the examples in `test/fixtures/store_urls.txt`.
A user name or password that is not valid UTF-8 once percent-decoded is
refused, and so is a host that is a wildcard address, `0.0.0.0` or any
spelling of `[::]`: servers listen on it, but it names no server.

In a file list, paths are separated by newlines, or by NUL when the list
contains one (`git ls-files -z`). Each is trimmed of surrounding white
space, empty ones are skipped, and a byte order mark at the start is
dropped.

Values are trimmed of surrounding white space, and an empty value counts
as unset. GitHub sets `GITHUB_HEAD_REF` to an empty string outside pull
requests.

The lane run is `mix deadheat.test`. It reads `DEADHEAT_MODE`,
`DEADHEAT_RUN_KEY`, `DEADHEAT_LANE`, `DEADHEAT_LANES`,
`DEADHEAT_REDIS_URL`, `DEADHEAT_SUITE`, `DEADHEAT_BRANCH` (with the same
fallbacks as above) and `DEADHEAT_TRUSTED_BRANCH` (default `main`).
With `DEADHEAT_DEBUG` set it prints a line for every claim and for every batch that
it repeats.

At the root of an umbrella the lane refuses to run: each application is a
suite of its own, with its own start, lanes and check. Lanes of one run
pass the same `--exclude`, `--include` and `--only`; nothing checks that.
With `--warnings-as-errors` a batch whose files compiled with a warning is
`failed`.

A lane writes the suite durations only when its branch is the trusted
branch and `GITHUB_HEAD_REF` is empty or unset. A pull request whose head
branch happens to be called `main` writes branch durations.

Two jobs in one workflow that run different projects, or one project on
different versions, must each have their own suite name. With the same
suite and run ID they would share one plan.

### TLS

With `rediss://` or `valkeys://`, start, check and the lanes speak TLS 1.2 or
1.3 and send no command, the login included, before the server has proved who it
is. Its certificate must come from an authority that the operating system
trusts, and must be valid for the host as the URL spells it: a name, or an IP
address that the certificate lists as an address. The address that a name
resolves to does not matter.

Nothing turns these checks off. Parameters in the URL, such as
`?insecure=true` or `#insecure`, have no effect. Not supported are:

- a store with a self-signed certificate, or one from an authority that the
  operating system does not trust. There is no setting for a certificate
  file. (The program, but not the lanes, follows OpenSSL's `SSL_CERT_FILE` and
  `SSL_CERT_DIR` where they are set.)
- client certificates. The store must not ask for one (`tls-auth-clients no`
  in Valkey and Redis).

What a failed connection means for `start`:

| What happened | `start` |
| --- | --- |
| The certificate is not trusted, has expired or is for another host | fails |
| The server refuses the handshake, or answers without TLS | fails |
| The certificates that this machine trusts cannot be read | fails |
| No connection, one closed without an answer, or silence for 5 seconds | `mode=static` |

The last row holds for two mistakes as well, because they cannot be told from
an outage: a server with TLS closes the connection of a `redis://` URL, and
Redis and Valkey without TLS keep silent towards a `rediss://` URL, as they
wait for the rest of a command. The message then says which scheme to check.
In mode `pull`, `check` and the lanes fail in every case.
