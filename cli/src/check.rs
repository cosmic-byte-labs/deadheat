//! `deadheat check`: fails when part of a run failed or was never done.

use std::fmt::Write;
use std::num::NonZeroU16;

use crate::error::Error;
use crate::planner::{Batch, Share};
use crate::settings::Check;
use crate::store::{LAYOUT, Run, with_store};
use crate::{count, say};

pub fn run(settings: &Check) -> Result<(), Error> {
    let message = match settings {
        Check::Static => "the run used the static split: NOTHING WAS VERIFIED\n  \
                          A lane job that did not run would not be noticed."
            .to_string(),
        Check::Pull { url, run_key } => {
            let key = run_key.clone();
            let run = with_store(url, move |store| store.run(&key))?.ok_or_else(|| {
                Error::Failed(format!("run {run_key} was not found or has expired"))
            })?;
            verify(run_key, &run)?
        }
    };
    say(&message);
    Ok(())
}

/// Returns the summary of a run that passed, or an error that names what
/// failed and what is missing.
fn verify(run_key: &str, run: &Run) -> Result<String, Error> {
    let layout = run.meta.get("layout").map_or("", String::as_str);
    if layout != LAYOUT {
        return Err(Error::Failed(format!(
            "run {run_key} has store layout {layout:?}, but this deadheat reads layout {LAYOUT:?}; \
             use the same version of deadheat everywhere"
        )));
    }
    let batches: usize = number(run_key, run, "batches")?;
    let lanes: NonZeroU16 = number(run_key, run, "lanes")?;
    let lanes = usize::from(lanes.get());
    let batches_text = count(batches, "batch", "batches");
    let shares_text = count(lanes, "fixed share", "fixed shares");
    for (expected, text, stored) in [
        (batches, &batches_text, run.plan.len()),
        (lanes, &shares_text, run.shares.len()),
    ] {
        if stored != expected {
            return Err(Error::Failed(format!(
                "run {run_key} is damaged: it should have {text}, but the store holds {stored}"
            )));
        }
    }

    let (mut failed, mut missing) = (String::new(), String::new());
    let (mut failed_batches, mut missing_batches, mut unclaimed) = (0, 0, false);
    let (mut failed_shares, mut missing_shares) = (0, 0);

    for (index, json) in run.plan.iter().enumerate() {
        let state = run.done.get(&format!("b{index}")).map(String::as_str);
        if state == Some("passed") {
            continue;
        }
        let holder = run.holders.get(&index.to_string());
        let files = serde_json::from_str(json).map(|batch: Batch| batch.files);
        if state.is_some() {
            failed_batches += 1;
            let lane = holder.map_or("an unknown lane".into(), |lane| format!("lane {lane}"));
            describe(
                &mut failed,
                &format!("batch {index}, failed in {lane}"),
                files,
            );
        } else {
            missing_batches += 1;
            unclaimed |= holder.is_none();
            let state = match holder {
                Some(lane) => format!("claimed by lane {lane} but never finished"),
                None => "never claimed by any lane".to_string(),
            };
            describe(&mut missing, &format!("batch {index}, {state}"), files);
        }
    }
    for lane in 1..=lanes {
        let state = run.done.get(&format!("s{lane}")).map(String::as_str);
        if state == Some("passed") {
            continue;
        }
        let json = run.shares.get(&lane.to_string()).map_or("", String::as_str);
        let files = serde_json::from_str(json).map(names);
        let title = format!("the fixed share of lane {lane}");
        if state.is_some() {
            failed_shares += 1;
            describe(&mut failed, &format!("{title}, failed"), files);
        } else {
            missing_shares += 1;
            describe(&mut missing, &format!("{title}, never finished"), files);
        }
    }

    if failed.is_empty() && missing.is_empty() {
        return Ok(format!(
            "run {run_key} is complete: {batches_text} and {shares_text} passed"
        ));
    }
    let mut report = format!(
        "run {run_key} did not pass\n  \
         {batches_text}: {failed_batches} failed, {missing_batches} not done\n  \
         {shares_text}: {failed_shares} failed, {missing_shares} not done\n{failed}{missing}"
    );
    if failed_batches > 0 {
        report += "\nTests failed in the lanes named above; see their logs. Running the job of a \
                   failed lane\nagain repeats its failed and unfinished batches, and its fixed share \
                   if that failed.\n";
    }
    if failed_shares > 0 {
        report += "\nA fixed share fails when its tests do, when an ExUnit.after_suite callback of \
                   its lane does\nnot return, or when a test module of its lane never finished; \
                   see the log of the lane. A\nlane that is run again repeats its fixed share if \
                   that failed, its failed and unfinished\nbatches, and the callbacks.\n";
    }
    if missing_batches + missing_shares > 0 {
        report += "\nWork is not done. If check ran before all lanes had ended, they may still be \
                   running.\nOtherwise a lane crashed, timed out, was cancelled or never started; \
                   see its log. A batch\nthat a lane has claimed runs when the job of that \
                   lane is run again. No other lane takes it\nover.\n";
    }
    if unclaimed {
        report += "\nA batch that no lane has claimed runs when the lanes whose fixed share never \
                   finished are\nrun again. A lane with a heavier fixed share than others leaves \
                   batches to them and does\nnot come back for those.\n";
    }
    Err(Error::Failed(report.trim_end().to_string()))
}

fn number<T: std::str::FromStr>(run_key: &str, run: &Run, field: &str) -> Result<T, Error> {
    let value = run.meta.get(field).map_or("", String::as_str);
    value.parse().map_err(|_| {
        Error::Failed(format!(
            "run {run_key} is damaged: its number of {field} is {value:?}"
        ))
    })
}

/// The files of a share, whole ones first.
fn names(share: Share) -> Vec<String> {
    let pieces = share.pieces.into_iter();
    let pieces = pieces.map(|piece| format!("{} (part of its tests)", piece.file));
    share.files.into_iter().chain(pieces).collect()
}

fn describe(report: &mut String, title: &str, files: serde_json::Result<Vec<String>>) {
    let files = match files {
        Ok(files) if files.is_empty() => vec!["(no files)".to_string()],
        Ok(files) => files,
        Err(_) => vec!["(its file list cannot be read)".to_string()],
    };
    // Writing to a String cannot fail.
    let _ = write!(report, "\n  {title}:\n    {}\n", files.join("\n    "));
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;

    fn map(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        let owned = |(key, value): &(&str, &str)| (key.to_string(), value.to_string());
        pairs.iter().map(owned).collect()
    }

    /// Two batches and two lanes, everything done.
    fn complete() -> Run {
        let batch =
            |file| format!(r#"{{"files":["{file}"],"predicted_ms":1,"failed_first":false}}"#);
        Run {
            meta: map(&[("layout", "1"), ("batches", "2"), ("lanes", "2")]),
            plan: vec![batch("test/a_test.exs"), batch("test/b_test.exs")],
            shares: map(&[
                ("1", r#"{"files":["test/c_test.exs"],"predicted_ms":1}"#),
                ("2", r#"{"files":[],"predicted_ms":0}"#),
            ]),
            holders: map(&[("0", "1"), ("1", "2")]),
            done: map(&[
                ("b0", "passed"),
                ("b1", "passed"),
                ("s1", "passed"),
                ("s2", "passed"),
            ]),
        }
    }

    fn failure(run: &Run) -> String {
        verify("s:1:1", run).unwrap_err().to_string()
    }

    #[test]
    fn a_complete_run_passes() {
        assert_eq!(
            verify("s:1:1", &complete()).unwrap(),
            "run s:1:1 is complete: 2 batches and 2 fixed shares passed"
        );
    }

    #[test]
    fn failed_work_fails_the_check() {
        let mut run = complete();
        run.done.insert("b1".into(), "failed".into());
        assert_eq!(
            failure(&run),
            "run s:1:1 did not pass
  2 batches: 1 failed, 0 not done
  2 fixed shares: 0 failed, 0 not done

  batch 1, failed in lane 2:
    test/b_test.exs

Tests failed in the lanes named above; see their logs. Running the job of a failed lane
again repeats its failed and unfinished batches, and its fixed share if that failed."
        );

        let mut run = complete();
        run.done.insert("s1".into(), "failed".into());
        assert_eq!(
            failure(&run),
            "run s:1:1 did not pass
  2 batches: 0 failed, 0 not done
  2 fixed shares: 1 failed, 0 not done

  the fixed share of lane 1, failed:
    test/c_test.exs

A fixed share fails when its tests do, when an ExUnit.after_suite callback of its lane does
not return, or when a test module of its lane never finished; see the log of the lane. A
lane that is run again repeats its fixed share if that failed, its failed and unfinished
batches, and the callbacks."
        );
    }

    #[test]
    fn a_piece_that_failed_or_never_finished_names_its_file() {
        let piece = r#"{"files":["test/c_test.exs"],"predicted_ms":1,
            "pieces":[{"file":"test/long_test.exs","tests":["M test a"],"owner":true}]}"#;
        let mut run = complete();
        run.shares.insert("1".into(), piece.into());
        assert!(verify("s:1:1", &run).is_ok());

        let files = "\n    test/c_test.exs\n    test/long_test.exs (part of its tests)\n";
        run.done.insert("s1".into(), "failed".into());
        let failed = format!("share of lane 1, failed:{files}");
        assert!(failure(&run).contains(&failed), "{}", failure(&run));

        run.done.remove("s1");
        let missing = format!("share of lane 1, never finished:{files}");
        assert!(failure(&run).contains(&missing), "{}", failure(&run));
    }

    #[test]
    fn only_passed_passes() {
        let mut run = complete();
        run.done.insert("b1".into(), String::new());
        assert!(failure(&run).contains("batch 1, failed in lane 2"));
    }

    #[test]
    fn missing_work_is_named() {
        let mut run = complete();
        run.done = map(&[("b9", "passed"), ("s1", "passed")]);
        run.holders.remove("1");
        assert_eq!(
            failure(&run),
            "run s:1:1 did not pass
  2 batches: 0 failed, 2 not done
  2 fixed shares: 0 failed, 1 not done

  batch 0, claimed by lane 1 but never finished:
    test/a_test.exs

  batch 1, never claimed by any lane:
    test/b_test.exs

  the fixed share of lane 2, never finished:
    (no files)

Work is not done. If check ran before all lanes had ended, they may still be running.
Otherwise a lane crashed, timed out, was cancelled or never started; see its log. A batch
that a lane has claimed runs when the job of that lane is run again. No other lane takes it
over.

A batch that no lane has claimed runs when the lanes whose fixed share never finished are
run again. A lane with a heavier fixed share than others leaves batches to them and does
not come back for those."
        );
    }

    #[test]
    fn a_damaged_run_or_another_layout_fails() {
        let mut run = complete();
        run.plan.pop();
        assert!(failure(&run).contains("is damaged"));

        let mut run = complete();
        run.meta.remove("lanes");
        assert!(failure(&run).contains("is damaged"));

        let mut run = complete();
        run.meta.insert("lanes".into(), "0".into());
        assert!(failure(&run).contains("its number of lanes is \"0\""));

        let mut run = complete();
        run.shares.remove("2");
        assert!(failure(&run).contains("should have 2 fixed shares, but the store holds 1"));

        let mut run = complete();
        run.meta.insert("layout".into(), "2".into());
        assert!(failure(&run).contains("store layout \"2\""));
    }

    #[test]
    fn a_run_without_batches_still_needs_its_shares() {
        let mut run = complete();
        run.meta.insert("batches".into(), "0".into());
        run.plan.clear();
        assert!(verify("s:1:1", &run).is_ok());
        run.done.remove("s2");
        assert!(failure(&run).contains("2 fixed shares: 0 failed, 1 not done"));
    }
}
