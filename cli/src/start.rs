//! `deadheat start`: plans a run and tells the lanes how to run it.

use std::collections::HashMap;
use std::ffi::OsStr;
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};

use sha2::{Digest, Sha256};

use crate::error::Error;
use crate::files;
use crate::planner::{self, Plan};
use crate::settings::{Start, StoreSettings};
use crate::store::{NewRun, Store, Written, with_store};
use crate::{count, say};

pub fn run(settings: &Start) -> Result<(), Error> {
    // Also without a store, so that a wrong pattern or list shows up in every
    // mode.
    let paths = files::collect(&settings.files)?;

    let mode = match &settings.store {
        None => {
            say("no store is set (--redis-url or DEADHEAT_REDIS_URL), using the static split");
            "static"
        }
        Some(StoreSettings { url, branch }) => match with_store(url, {
            let (settings, branch) = (settings.clone(), branch.clone());
            move |store| plan_run(store, &settings, &branch, paths)
        }) {
            Ok(summary) => {
                say(&summary);
                "pull"
            }
            Err(Error::Store(reason)) => {
                say(&format!("{reason}; using the static split"));
                "static"
            }
            Err(error) => return Err(error),
        },
    };
    publish(&format!("mode={mode}\nrun_key={}\n", settings.run_key))
}

/// Writes the plan to the store and returns a summary for the log.
fn plan_run(
    store: &mut Store,
    settings: &Start,
    branch: &str,
    paths: Vec<String>,
) -> Result<String, Error> {
    let files_sha256 = files_sha256(&paths);
    let history = store.history(&settings.suite, branch, paths)?;
    let lane_time = planner::lane_time(&history.lane_ms, settings.lanes);
    let plan = planner::plan(
        &history.files,
        &history.failed,
        settings.lanes,
        planner::default_divisor(settings.lanes),
        planner::DEFAULT_FLOOR_MS,
        lane_time.filter(|_| settings.split_tests),
    );
    let run = NewRun {
        run_key: &settings.run_key,
        suite: &settings.suite,
        branch,
        lanes: settings.lanes,
        files: history.files.len(),
        files_sha256: &files_sha256,
    };
    match store.write_plan(&run, &plan)? {
        Written::New => Ok(summary(settings, &history.files, lane_time, &plan)),
        Written::Existing(meta) => {
            same_run(&run, &meta)?;
            Ok(format!(
                "run {} was already planned by an identical start; nothing written",
                settings.run_key
            ))
        }
    }
}

/// Identifies the run's files, which must be sorted.
fn files_sha256(paths: &[String]) -> String {
    let mut hash = Sha256::new();
    for path in paths {
        hash.update(path);
        hash.update("\n");
    }
    let hash = hash.finalize();
    hash.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Fails when the existing run is not the one this start would have written.
fn same_run(run: &NewRun, meta: &HashMap<String, String>) -> Result<(), Error> {
    let field = |name| meta.get(name).map_or("unknown", String::as_str);
    let mut differences = String::new();
    for (name, own) in run.identity() {
        if field(name) == own {
            continue;
        }
        differences += &if name == "files_sha256" {
            let files = field("files");
            format!(
                "\n    files: a list of {files} there, another list of {} here",
                run.files
            )
        } else {
            format!("\n    {name}: {} there, {own} here", field(name))
        };
    }
    if differences.is_empty() {
        return Ok(());
    }
    Err(Error::Failed(format!(
        "run {} was already planned by a different job:{differences}\n  \
         Two different jobs are using one run key. Give each its own suite name, with --suite \
         or DEADHEAT_SUITE.",
        run.run_key
    )))
}

fn summary(
    settings: &Start,
    files: &[planner::File],
    lane_time: Option<u64>,
    plan: &Plan,
) -> String {
    let failed_first = plan.batches.iter().filter(|b| b.failed_first).count();
    let whole: usize = plan.shares.iter().map(|share| share.files.len()).sum();
    let pieces = plan.shares.iter().flat_map(|share| &share.pieces);
    let split = pieces.filter(|piece| piece.owner).count();
    let fixed = whole + split;
    let split = match lane_time {
        _ if !settings.split_tests => "off".to_string(),
        _ if settings.lanes.get() == 1 => "no file, as there is one lane".to_string(),
        None => "no file, as no lane time is known yet".to_string(),
        Some(ms) => {
            let files = count(split, "file", "files");
            let (seconds, tenths) = (ms / 1000, ms % 1000 / 100);
            format!("{files} by test, expected lane time {seconds}.{tenths} s")
        }
    };
    let unknown = files.iter().filter(|f| f.duration_ms.is_none()).count();
    format!(
        "planned run {} for {}
  files:   {}, of which {fixed} in fixed shares and {unknown} without a recorded duration
  batches: {}, of which {failed_first} failed-first
  split:   {split}",
        settings.run_key,
        count(settings.lanes.get().into(), "lane", "lanes"),
        files.len(),
        plan.batches.len(),
    )
}

/// Hands the result to the next CI steps.
fn publish(lines: &str) -> Result<(), Error> {
    if let Some(name) = std::env::var_os("GITHUB_OUTPUT").filter(|name| !name.is_empty()) {
        let lines = if ends_within_a_line(&name) {
            format!("\n{lines}")
        } else {
            lines.to_string()
        };
        OpenOptions::new()
            .create(true)
            .append(true)
            .open(&name)
            .and_then(|mut file| file.write_all(lines.as_bytes()))
            .map_err(|e| Error::Failed(format!("cannot write to GITHUB_OUTPUT: {e}")))?;
    }
    std::io::stdout()
        .write_all(lines.as_bytes())
        .map_err(|e| Error::Failed(format!("cannot write to standard output: {e}")))
}

/// Whether another step wrote to the file and left out the last newline.
fn ends_within_a_line(name: &OsStr) -> bool {
    let mut last = [0];
    let read = File::open(name).and_then(|mut file| {
        // Fails for an empty file.
        file.seek(SeekFrom::End(-1))?;
        file.read_exact(&mut last)
    });
    read.is_ok() && last != *b"\n"
}
