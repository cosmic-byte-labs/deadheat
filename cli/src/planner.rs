//! Cuts a run into batches and shares. Pure: the same input, in any order,
//! gives the same plan.

use std::cmp::Reverse;
use std::collections::{BTreeSet, HashSet};
use std::num::{NonZeroU16, NonZeroU64};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// The smallest target for a batch.
pub const DEFAULT_FLOOR_MS: u64 = 5000;

/// The duration of every file when none is known at all.
const FALLBACK_DURATION_MS: u32 = 1000;

/// Added to every duration, which leaves out what compiling and loading the
/// file costs. Without it a batch would take thousands of fast files. Loading
/// took 10 ms for a file of 4 tests and 84 ms for one of 25 on a fast desktop;
/// a CI machine is slower.
const LOAD_MS: u64 = 100;

/// The lanes record the tests of sync files whose tests together take longer than
/// this. No other file is split, however short the lanes are.
pub const SPLIT_FLOOR_MS: u64 = 30_000;

const TWO: NonZeroU64 = NonZeroU64::new(2).unwrap();

/// A batch aims for this fraction of the work that is left: half a lane's part.
pub fn default_divisor(lanes: NonZeroU16) -> NonZeroU64 {
    NonZeroU64::from(lanes).saturating_mul(TWO)
}

/// How long a lane is going to take, given what each lane of an earlier run took:
/// the median, scaled when that run had another number of lanes. `None` when
/// nothing is recorded.
///
/// A lane that has to run a file longer than the others last does not raise the
/// median, so the file is found to be longer than it.
pub fn lane_time(recorded: &[u32], lanes: NonZeroU16) -> Option<u64> {
    let median = u64::from(median(recorded.to_vec())?);
    Some(median * recorded.len() as u64 / u64::from(lanes.get()))
}

/// A test file with what earlier runs recorded about it.
#[derive(Debug, Clone)]
pub struct File {
    pub path: String,
    /// 32 bits hold 49 days, and keep every sum within 64 bits.
    pub duration_ms: Option<u32>,
    pub kind: Option<Kind>,
    /// What each test of a long sync file took, under names that are unique in
    /// the file. Empty for other files.
    pub tests: Vec<(String, u32)>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Kind {
    Async,
    Sync,
    Grouped,
}

#[derive(Debug, PartialEq)]
pub struct Plan {
    /// In claim order.
    pub batches: Vec<Batch>,
    /// One per lane, lane 1 first.
    pub shares: Vec<Share>,
}

#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub struct Batch {
    pub files: Vec<String>,
    pub predicted_ms: u64,
    pub failed_first: bool,
}

#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Share {
    pub files: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pieces: Vec<Piece>,
    pub predicted_ms: u64,
}

/// The part of a split file that one lane runs.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub struct Piece {
    pub file: String,
    pub tests: Vec<String>,
    /// The lane also runs the tests of the file that no piece names. True for
    /// one piece of each file.
    pub owner: bool,
}

struct Weighted<'a> {
    path: &'a str,
    /// Set for one test of a file that is split.
    test: Option<&'a str>,
    /// The duration, and `LOAD_MS` for a whole file.
    ms: u64,
}

/// Plans `files`, which must hold each path once. `failed` may name files that
/// are not part of this run. A sync file is split by test when its tests together
/// take longer than `lane_time_ms`: a lane that ran it whole would end after the
/// others, however few batches it claims. Without that time none is split.
pub fn plan(
    files: &[File],
    failed: &HashSet<String>,
    lanes: NonZeroU16,
    divisor: NonZeroU64,
    floor_ms: u64,
    lane_time_ms: Option<u64>,
) -> Plan {
    let split_over = lane_time_ms.map(|ms| ms.max(SPLIT_FLOOR_MS));
    let default = median(files.iter().filter_map(|file| file.duration_ms).collect())
        .unwrap_or(FALLBACK_DURATION_MS);

    let (mut fixed, mut failed_first, mut rest) = (Vec::new(), Vec::new(), Vec::new());
    for file in files {
        let group = match file.kind {
            Some(Kind::Sync | Kind::Grouped) => &mut fixed,
            Some(Kind::Async) | None if failed.contains(&file.path) => &mut failed_first,
            Some(Kind::Async) | None => &mut rest,
        };
        // The duration of a file that was split in earlier runs is out of date.
        let of_tests: u64 = file.tests.iter().map(|(_, ms)| u64::from(*ms)).sum();
        if file.kind == Some(Kind::Sync) && split_over.is_some_and(|limit| of_tests > limit) {
            group.extend(file.tests.iter().map(|(test, ms)| Weighted {
                path: &file.path,
                test: Some(test),
                ms: u64::from(*ms),
            }));
            continue;
        }
        let duration = if file.tests.is_empty() {
            u64::from(file.duration_ms.unwrap_or(default))
        } else {
            of_tests
        };
        group.push(Weighted {
            path: &file.path,
            test: None,
            ms: LOAD_MS + duration,
        });
    }

    let shares = share_out(fixed, lanes);
    let divisor = divisor.max(leveling_divisor(&shares, floor_ms));
    let mut batches = cut(failed_first, true, |_| floor_ms);
    batches.extend(cut(rest, false, |remaining| {
        floor_ms.max(remaining / divisor)
    }));
    Plan { batches, shares }
}

/// A lane whose share is heavier than others leaves them the end of the queue
/// (see `docs/store.md`), but can only stop between two batches. All lanes with
/// a lighter share together have to catch up by `behind` ms. Cutting the work
/// for that into `behind / floor_ms` batches keeps each near `floor_ms` of a
/// lane's time, however many files a lane runs at once.
fn leveling_divisor(shares: &[Share], floor_ms: u64) -> NonZeroU64 {
    let weights = || shares.iter().map(|share| share.predicted_ms);
    let heaviest = weights().max().unwrap_or(0);
    let behind: u64 = weights().map(|ms| heaviest - ms).sum();
    NonZeroU64::new(behind / floor_ms.max(1)).unwrap_or(NonZeroU64::MIN)
}

/// The middle value; for an even count the mean of the two middle values,
/// rounded down.
fn median(mut values: Vec<u32>) -> Option<u32> {
    values.sort_unstable();
    let upper = *values.get(values.len() / 2)?;
    if values.len() % 2 == 1 {
        return Some(upper);
    }
    let lower = values[values.len() / 2 - 1];
    Some(lower.midpoint(upper))
}

/// Largest first, ties by the SHA-256 of the path and then by the test.
fn sort(files: &mut [Weighted]) {
    files.sort_by_cached_key(|file| {
        (
            Reverse(file.ms),
            <[u8; 32]>::from(Sha256::digest(file.path)),
            file.test,
        )
    });
}

/// Cuts files into batches. `target` gives a batch's target from the weight
/// not yet cut; only a batch of a single file may exceed it.
fn cut(mut files: Vec<Weighted>, failed_first: bool, target: impl Fn(u64) -> u64) -> Vec<Batch> {
    sort(&mut files);
    let mut remaining: u64 = files.iter().map(|file| file.ms).sum();
    let mut batches = Vec::new();
    let mut files = files.into_iter().peekable();

    while let Some(first) = files.next() {
        let target = target(remaining);
        let mut batch = Batch {
            files: vec![first.path.to_string()],
            predicted_ms: first.ms,
            failed_first,
        };
        while let Some(next) = files.next_if(|next| batch.predicted_ms + next.ms <= target) {
            batch.files.push(next.path.to_string());
            batch.predicted_ms += next.ms;
        }
        remaining -= batch.predicted_ms;
        batches.push(batch);
    }
    batches
}

/// Gives each file, and each test of a split file, to the lane with the lightest
/// share so far.
fn share_out(mut files: Vec<Weighted>, lanes: NonZeroU16) -> Vec<Share> {
    sort(&mut files);
    let mut shares: Vec<Share> = (0..lanes.get()).map(|_| Share::default()).collect();
    for file in &files {
        // min_by_key returns the first of equals: the lower lane number.
        let Some(lightest) = shares.iter_mut().min_by_key(|share| share.predicted_ms) else {
            continue;
        };
        lightest.predicted_ms += file.ms;
        let Some(test) = file.test else {
            lightest.files.push(file.path.to_string());
            continue;
        };
        let piece = lightest.pieces.iter_mut().find(|p| p.file == file.path);
        if let Some(piece) = piece {
            piece.tests.push(test.to_string());
        } else {
            // Every lane with a piece loads the file.
            lightest.predicted_ms += LOAD_MS;
            lightest.pieces.push(Piece {
                file: file.path.to_string(),
                tests: vec![test.to_string()],
                owner: false,
            });
        }
    }
    let split = files.iter().filter(|file| file.test.is_some());
    for path in split.map(|file| file.path).collect::<BTreeSet<_>>() {
        name_owner(&mut shares, path);
    }
    shares
}

/// Makes the lowest lane with a piece of the file its owner. A file that only one
/// lane has is not split after all.
fn name_owner(shares: &mut [Share], path: &str) {
    let mut holders = shares.iter_mut().filter_map(|share| {
        let index = share.pieces.iter().position(|piece| piece.file == path)?;
        Some((share, index))
    });
    let Some((share, index)) = holders.next() else {
        return;
    };
    if holders.next().is_some() {
        share.pieces[index].owner = true;
    } else {
        share.files.push(share.pieces.remove(index).file);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(name: &str, duration_ms: impl Into<Option<u32>>, kind: Option<Kind>) -> File {
        File {
            path: path(name),
            duration_ms: duration_ms.into(),
            kind,
            tests: Vec::new(),
        }
    }

    /// A sync file with test history. Its own duration is out of date.
    fn tested(name: &str, tests: &[(&str, u32)]) -> File {
        let tests = tests.iter().map(|(test, ms)| (test.to_string(), *ms));
        File {
            tests: tests.collect(),
            ..file(name, 999_999, Some(Kind::Sync))
        }
    }

    fn piece(name: &str, tests: &[&str], owner: bool) -> Piece {
        Piece {
            file: path(name),
            tests: tests.iter().map(ToString::to_string).collect(),
            owner,
        }
    }

    /// An async file.
    fn pulled(name: &str, duration_ms: impl Into<Option<u32>>) -> File {
        file(name, duration_ms, Some(Kind::Async))
    }

    fn path(name: &str) -> String {
        format!("test/{name}_test.exs")
    }

    fn paths(names: &[&str]) -> Vec<String> {
        names.iter().map(|name| path(name)).collect()
    }

    fn batch(names: &[&str], predicted_ms: u64, failed_first: bool) -> Batch {
        Batch {
            files: paths(names),
            predicted_ms,
            failed_first,
        }
    }

    fn share(names: &[&str], predicted_ms: u64) -> Share {
        Share {
            files: paths(names),
            pieces: vec![],
            predicted_ms,
        }
    }

    fn plan_with_defaults(files: &[File], failed: &[&str], lanes: u16) -> Plan {
        // So short that every file over the floor is split.
        plan_after(Some(0), files, failed, lanes)
    }

    fn plan_after(lane_time: Option<u64>, files: &[File], failed: &[&str], lanes: u16) -> Plan {
        let lanes = NonZeroU16::new(lanes).unwrap();
        let failed = paths(failed).into_iter().collect();
        let divisor = default_divisor(lanes);
        plan(files, &failed, lanes, divisor, DEFAULT_FLOOR_MS, lane_time)
    }

    /// Input for the hand-worked plan. Known durations, sorted: 900 x4,
    /// 1900 x2, 2900 x11, 3900 x2, 4900. The two middle ones of these 20 are
    /// 2900, so that is m05's too. Every file weighs 100 more than that.
    fn worked_input() -> Vec<File> {
        vec![
            pulled("u1", 900),
            pulled("u2", 900),
            pulled("t1", 1900),
            pulled("t2", 1900),
            pulled("m01", 2900),
            pulled("m02", 2900),
            pulled("m03", 2900),
            pulled("m04", 2900),
            file("m05", None, None),
            pulled("m06", 2900),
            pulled("m07", 2900),
            pulled("m08", 2900),
            pulled("m09", 2900),
            pulled("m10", 2900),
            pulled("a", 3900),
            // In the failed set.
            pulled("x", 3900),
            pulled("y", 900),
            pulled("z", 2900),
            // Fixed.
            file("p", 4900, Some(Kind::Sync)),
            file("q", 2900, Some(Kind::Grouped)),
            file("r", 900, Some(Kind::Sync)),
        ]
    }

    /// Worked on paper for 2 lanes: divisor 4, floor 5000. Tie order taken
    /// from `sha256sum`: m04 m01 m09 m05 m02 m03 m10 m06 m08 m07, t1 t2, u2 u1.
    #[test]
    fn a_plan_worked_by_hand() {
        let expected = Plan {
            batches: vec![
                // Failed, target 5000: 4000 + 3000 is too much.
                batch(&["x"], 4000, true),
                batch(&["z", "y"], 4000, true),
                // The rest is 40000. Target 10000, reached exactly.
                batch(&["a", "m04", "m01"], 10000, false),
                // 30000 left, target 7500.
                batch(&["m09", "m05"], 6000, false),
                // 24000 left, target 6000.
                batch(&["m02", "m03"], 6000, false),
                // 18000 left, a quarter is 4500, so from here on the floor.
                batch(&["m10"], 3000, false),
                batch(&["m06"], 3000, false),
                batch(&["m08"], 3000, false),
                // 3000 + 2000 reaches the floor exactly.
                batch(&["m07", "t1"], 5000, false),
                // 4000 left.
                batch(&["t2", "u2", "u1"], 4000, false),
            ],
            // r goes to lane 2: 3000 is lighter than 5000. It has failed
            // before, but fixed files are never pulled.
            shares: vec![share(&["p"], 5000), share(&["q", "r"], 4000)],
        };
        let failed = ["x", "y", "z", "r", "deleted"];
        assert_eq!(plan_with_defaults(&worked_input(), &failed, 2), expected);
    }

    #[test]
    fn input_order_does_not_matter() {
        let failed = ["x", "y", "z"];
        let mut files = worked_input();
        let expected = plan_with_defaults(&files, &failed, 2);
        for _ in 0..files.len() {
            files.rotate_left(1);
            assert_eq!(plan_with_defaults(&files, &failed, 2), expected);
        }
        files.reverse();
        assert_eq!(plan_with_defaults(&files, &failed, 2), expected);
    }

    #[test]
    fn every_file_is_planned_once() {
        let files: Vec<File> = (0..500u32)
            .map(|i| {
                let kind = [None, Some(Kind::Async), Some(Kind::Sync)][i as usize % 3];
                let duration = (i % 7 != 0).then_some(i * i % 9001);
                file(&i.to_string(), duration, kind)
            })
            .collect();
        let plan = plan_with_defaults(&files, &["1", "3", "4"], 5);

        let batched = plan.batches.iter().flat_map(|batch| &batch.files);
        let shared = plan.shares.iter().flat_map(|share| &share.files);
        let mut planned: Vec<_> = batched.chain(shared).collect();
        planned.sort();
        let mut expected: Vec<_> = files.iter().map(|file| &file.path).collect();
        expected.sort();
        assert_eq!(planned, expected);
        assert!(plan.batches.iter().all(|batch| !batch.files.is_empty()));
    }

    #[test]
    fn without_history_every_file_lasts_a_second_and_is_pulled() {
        let files: Vec<File> = (0..12).map(|i| file(&i.to_string(), None, None)).collect();
        let plan = plan_with_defaults(&files, &[], 1);
        let predicted: Vec<_> = plan.batches.iter().map(|b| b.predicted_ms).collect();
        // Each file weighs 1100. Targets: 13200 / 2, then the floor.
        assert_eq!(predicted, [6600, 4400, 2200]);
        assert_eq!(plan.shares, [share(&[], 0)]);
    }

    #[test]
    fn an_unknown_file_lasts_the_median_of_the_known_ones() {
        // Fixed files count as known too.
        let files = [
            pulled("a", 100),
            file("b", 9000, Some(Kind::Sync)),
            pulled("c", 300),
            file("new", None, Some(Kind::Grouped)),
        ];
        let plan = plan_with_defaults(&files, &[], 2);
        assert_eq!(plan.shares, [share(&["b"], 9100), share(&["new"], 400)]);
    }

    #[test]
    fn medians() {
        assert_eq!(median(vec![]), None);
        assert_eq!(median(vec![7]), Some(7));
        assert_eq!(median(vec![9, 1, 5]), Some(5));
        assert_eq!(median(vec![10, 1, 4, 5]), Some(4));
        assert_eq!(median(vec![u32::MAX, u32::MAX]), Some(u32::MAX));
    }

    #[test]
    fn ties_are_broken_by_the_hash_of_the_path() {
        // sha256sum: a 0d6f.., c 6af2.., b b4e4..
        let files = [pulled("a", 9000), pulled("b", 9000), pulled("c", 9000)];
        let plan = plan_with_defaults(&files, &[], 2);
        let order: Vec<_> = plan.batches.into_iter().flat_map(|b| b.files).collect();
        assert_eq!(order, paths(&["a", "c", "b"]));
    }

    #[test]
    fn failed_files_are_cut_at_the_floor_however_much_is_left() {
        let files: Vec<File> = (0..100).map(|i| pulled(&i.to_string(), 2000)).collect();
        let names: Vec<String> = (0..100).map(|i| i.to_string()).collect();
        let names: Vec<&str> = names.iter().map(String::as_str).collect();
        let plan = plan_with_defaults(&files, &names, 1);
        assert_eq!(plan.batches.len(), 50);
        assert!(plan.batches.iter().all(|b| b.failed_first));
        assert!(plan.batches.iter().all(|b| b.predicted_ms == 4200));
    }

    #[test]
    fn a_failed_path_that_is_not_in_the_run_is_ignored() {
        let plan = plan_with_defaults(&[pulled("a", 10)], &["deleted"], 1);
        assert_eq!(plan.batches, [batch(&["a"], 110, false)]);
    }

    #[test]
    fn fixed_files_go_to_the_lightest_lane_and_ties_to_the_lower_one() {
        let sync = |name, ms| file(name, ms, Some(Kind::Sync));
        let files = [sync("a", 50), sync("b", 40), sync("c", 30), sync("d", 20)];
        // a:1, b:2, c:3, d:3 (130), then e: 150, 140 and 250 stand, so lane 2.
        let plan = plan_with_defaults(&[&files[..], &[sync("e", 5)]].concat(), &[], 3);
        assert_eq!(plan.batches, []);
        assert_eq!(
            plan.shares,
            [
                share(&["a"], 150),
                share(&["b", "e"], 245),
                share(&["c", "d"], 250)
            ]
        );
        let first = plan_with_defaults(&[sync("a", 1)], &[], 3).shares;
        assert_eq!(first, [share(&["a"], 101), share(&[], 0), share(&[], 0)]);
    }

    /// Shares of 231, 65, 65 and 65 s: the other lanes are 498 s behind. A lane
    /// that runs 4 files at a time stops when 4 x 498 s of files are left, and
    /// one that runs 16 when 16 x 498 s are.
    #[test]
    fn batches_are_small_where_a_lane_with_a_heavy_share_stops() {
        let mut files: Vec<File> = (0..9000).map(|i| pulled(&i.to_string(), 900)).collect();
        let heavy = |name, ms| file(name, ms, Some(Kind::Sync));
        files.extend([heavy("s1", 230_900), heavy("s2", 64_900)]);
        files.extend([heavy("s3", 64_900), heavy("s4", 64_900)]);
        let plan = plan_with_defaults(&files, &[], 4);

        let mut left = 9_000_000;
        for batch in &plan.batches {
            for cases in [4, 16] {
                let stops = cases * 498_000;
                if left - batch.predicted_ms <= stops && stops < left {
                    let wall = batch.predicted_ms / cases;
                    assert!((4000..=5100).contains(&wall), "{wall} ms");
                }
            }
            left -= batch.predicted_ms;
        }
        assert_eq!(left, 0);

        // With even shares nothing changes: an eighth of what is left.
        files.truncate(9000);
        let plan = plan_with_defaults(&files, &[], 4);
        assert_eq!(plan.batches[0].predicted_ms, 9_000_000 / 8);
    }

    #[test]
    fn a_long_sync_file_is_dealt_by_test() {
        let long = [("M a", 20_000), ("M b", 9000), ("N a", 9000), ("N c", 0)];
        let files = [tested("long", &long), file("whole", 8000, Some(Kind::Sync))];
        let shares = [
            // Lane 2 is lighter until it has `whole`, which leaves `N c` to lane 1.
            Share {
                pieces: vec![piece("long", &["M a", "N c"], true)],
                ..share(&[], 100 + 20_000)
            },
            Share {
                pieces: vec![piece("long", &["M b", "N a"], false)],
                ..share(&["whole"], 100 + 9000 + 9000 + 100 + 8000)
            },
        ];
        assert_eq!(plan_with_defaults(&files, &[], 2).shares, shares);

        let json = serde_json::to_string(&shares[0]).unwrap();
        let long = path("long");
        assert_eq!(
            json,
            format!(
                r#"{{"files":[],"pieces":[{{"file":"{long}","tests":["M a","N c"],"owner":true}}],"predicted_ms":20100}}"#
            )
        );
        assert_eq!(serde_json::from_str::<Share>(&json).unwrap(), shares[0]);
    }

    #[test]
    fn every_test_is_planned_once_and_every_split_file_has_one_owner() {
        let names: Vec<String> = (0..60).map(|i| format!("M test {i}")).collect();
        let tests = (0..).step_by(97).zip(&names);
        let tests: Vec<_> = tests.map(|(ms, name)| (name.as_str(), ms)).collect();
        let mut files = vec![tested("a", &tests), tested("b", &tests)];
        files.push(file("c", 40_000, Some(Kind::Sync)));
        let expected = plan_with_defaults(&files, &[], 7);
        for name in ["a", "b"] {
            let pieces = expected.shares.iter().flat_map(|share| &share.pieces);
            let pieces: Vec<_> = pieces.filter(|piece| piece.file == path(name)).collect();
            assert!(pieces.len() > 1);
            assert_eq!(pieces.iter().filter(|piece| piece.owner).count(), 1);
            let mut planned: Vec<_> = pieces.iter().flat_map(|piece| &piece.tests).collect();
            planned.sort();
            let mut all: Vec<_> = names.iter().collect();
            all.sort();
            assert_eq!(planned, all);
        }

        // The history of tests comes in no particular order.
        files[0].tests.reverse();
        files.reverse();
        assert_eq!(plan_with_defaults(&files, &[], 7), expected);
    }

    #[test]
    fn a_file_is_whole_when_it_is_short_or_one_lane_has_all_of_it() {
        // Not longer than the floor. It weighs what its tests take.
        let short = tested("a", &[("M a", 20_000), ("M b", 10_000)]);
        let plan = plan_with_defaults(&[short], &[], 2);
        assert_eq!(plan.shares, [share(&["a"], 30_100), share(&[], 0)]);

        let long = tested("a", &[("M a", 20_000), ("M b", 10_001)]);
        let plan = plan_with_defaults(std::slice::from_ref(&long), &[], 1);
        assert_eq!(plan.shares, [share(&["a"], 30_101)]);
        assert_eq!(
            plan_with_defaults(&[long], &[], 2).shares[1].pieces.len(),
            1
        );
    }

    #[test]
    fn only_files_longer_than_a_lane_are_split() {
        let files = [
            tested("long", &[("M a", 50_000), ("M b", 40_000)]),
            tested("short", &[("M a", 25_000), ("M b", 15_000)]),
            tested("tiny", &[("M a", 15_000), ("M b", 15_000)]),
        ];
        let split = |lane_time| {
            let shares = plan_after(lane_time, &files, &[], 2).shares;
            let pieces = shares.into_iter().flat_map(|share| share.pieces);
            let files: BTreeSet<_> = pieces.map(|piece| piece.file).collect();
            Vec::from_iter(files)
        };
        assert_eq!(split(Some(89_999)), paths(&["long"]));
        assert_eq!(split(Some(40_000)), paths(&["long"]));
        assert_eq!(split(Some(39_999)), paths(&["long", "short"]));
        // Never a file of 30 s.
        assert_eq!(split(Some(1)), paths(&["long", "short"]));

        // Whole files weigh what their tests take.
        let whole = [share(&["long"], 90_100), share(&["short", "tiny"], 70_200)];
        for lane_time in [Some(90_000), None] {
            assert_eq!(plan_after(lane_time, &files, &[], 2).shares, whole);
        }
    }

    #[test]
    fn the_lane_time_is_the_median_scaled_to_the_number_of_lanes() {
        let lane_time =
            |recorded: &[u32], lanes| super::lane_time(recorded, NonZeroU16::new(lanes).unwrap());
        assert_eq!(lane_time(&[], 4), None);
        // One lane has a file of 600 s, which is longer than this.
        assert_eq!(lane_time(&[210, 600, 190, 200], 4), Some(205));
        assert_eq!(lane_time(&[600, 200], 2), Some(400));
        // The same work on other numbers of lanes.
        assert_eq!(lane_time(&[210, 600, 190, 200], 8), Some(102));
        assert_eq!(lane_time(&[210, 600, 190, 200], 2), Some(410));
        assert_eq!(lane_time(&[800], 4), Some(200));
        let longest = u64::from(u32::MAX) * 3;
        assert_eq!(lane_time(&[u32::MAX; 3], 1), Some(longest));
    }

    /// Durations of 0 ms leave only what loading costs.
    #[test]
    fn fast_files_are_spread_over_batches_and_lanes() {
        let fast = |kind| -> Vec<File> {
            let files = 0..200;
            files.map(|i| file(&i.to_string(), 0, Some(kind))).collect()
        };
        // Targets: 20000 / 2, then the floor.
        let plan = plan_with_defaults(&fast(Kind::Async), &[], 1);
        let sizes: Vec<_> = plan.batches.iter().map(|b| b.files.len()).collect();
        assert_eq!(sizes, [100, 50, 50]);
        let plan = plan_with_defaults(&fast(Kind::Sync), &[], 4);
        assert!(plan.shares.iter().all(|share| share.files.len() == 50));
    }

    #[test]
    fn a_huge_file_is_a_batch_of_its_own() {
        let plan = plan_with_defaults(&[pulled("a", u32::MAX), pulled("b", 1)], &[], 4);
        let huge = batch(&["a"], u64::from(u32::MAX) + 100, false);
        assert_eq!(plan.batches, [huge, batch(&["b"], 101, false)]);
    }

    #[test]
    fn no_files_give_no_batches_and_empty_shares() {
        let plan = plan_with_defaults(&[], &["a"], 2);
        assert_eq!(plan.batches, []);
        assert_eq!(plan.shares, [share(&[], 0), share(&[], 0)]);
    }
}
