# ExUnit notes

How Deadheat drives ExUnit inside a lane, and the limits that follow from it.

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
