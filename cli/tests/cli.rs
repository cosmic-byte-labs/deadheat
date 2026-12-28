//! Drives the built program. Tests that need a store use the one named by
//! `DEADHEAT_TEST_REDIS_URL`, or for TLS that of `DEADHEAT_TEST_TLS_URL`, which
//! `test/support/tls_store.sh` starts, and are skipped without it. Each uses suite
//! names of its own and removes its keys.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use redis::Commands;

/// A project directory and a suite name that no other test uses.
struct Project {
    root: PathBuf,
    suite: String,
    /// The only authority that the program trusts, instead of the machine's.
    authority: Option<PathBuf>,
}

impl Project {
    fn new(name: &str, files: &[&str]) -> Project {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
        let suite = format!("test-{name}-{}-{}", std::process::id(), now.as_nanos());
        let root = Path::new(env!("CARGO_TARGET_TMPDIR")).join(&suite);
        for file in files {
            let path = root.join(file);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, "").unwrap();
        }
        std::fs::create_dir_all(&root).unwrap();
        Project {
            root,
            suite,
            authority: None,
        }
    }

    fn trust(&mut self, tls: &TestTls) {
        self.authority = Some(tls.authority.clone());
    }

    /// The program, in the project directory, without this machine's settings.
    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_deadheat"));
        command.args(args).current_dir(&self.root).env_clear();
        if let Some(file) = &self.authority {
            command.env("SSL_CERT_FILE", file);
        }
        command
    }

    fn start(&self, url: &str, extra: &[&str]) -> Output {
        let suite = self.suite.as_str();
        let mut args = vec!["start", "--lanes=2", "--run-id=1", "--branch=feature/x"];
        args.extend(["--suite", suite, "--redis-url", url]);
        args.extend(extra);
        self.command(&args).output().unwrap()
    }

    fn check(&self, url: &str) -> Output {
        let run_key = self.run_key();
        let args = ["check", "--mode=pull", "--run-key", &run_key];
        let mut command = self.command(&args);
        command.env("DEADHEAT_REDIS_URL", url).output().unwrap()
    }

    fn run_key(&self) -> String {
        format!("{}:1:1", self.suite)
    }

    fn outputs(&self, mode: &str) -> String {
        format!("mode={mode}\nrun_key={}\n", self.run_key())
    }
}

impl Drop for Project {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// A setting of the tests. Says that the test is skipped when it is missing.
fn setting(name: &str, project: &Project) -> Option<String> {
    let value = std::env::var(name).ok();
    if value.is_none() {
        // Written directly, because the test harness hides eprintln!.
        let _ = writeln!(
            std::io::stderr(),
            "SKIPPED, {name} is not set: {}",
            project.suite
        );
    }
    value
}

/// The store of `test/support/tls_store.sh`, on this port of 127.0.0.1. Its
/// certificate is valid for `localhost`, `127.0.0.1` and `::1`.
struct TestTls {
    port: u16,
    authority: PathBuf,
}

impl TestTls {
    fn from_env(project: &Project) -> Option<TestTls> {
        let url = setting("DEADHEAT_TEST_TLS_URL", project)?;
        let port = url.strip_prefix("rediss://localhost:").unwrap();
        Some(TestTls {
            port: port.parse().unwrap(),
            authority: setting("DEADHEAT_TEST_TLS_CA", project)?.into(),
        })
    }
}

/// A connection that removes the project's keys at the end of the test.
struct TestStore {
    url: String,
    connection: redis::Connection,
    suite: String,
}

impl TestStore {
    fn open(project: &Project) -> Option<TestStore> {
        let url = setting("DEADHEAT_TEST_REDIS_URL", project)?;
        let client = redis::Client::open(url.as_str()).unwrap();
        Some(TestStore {
            connection: client.get_connection().unwrap(),
            url,
            suite: project.suite.clone(),
        })
    }

    fn open_tls(project: &Project) -> Option<(TestStore, TestTls)> {
        let tls = TestTls::from_env(project)?;
        let certificates = redis::TlsCertificates {
            client_tls: None,
            root_cert: Some(std::fs::read(&tls.authority).unwrap()),
        };
        let url = format!("rediss://localhost:{}", tls.port);
        let client = redis::Client::build_with_tls(url.as_str(), certificates).unwrap();
        let store = TestStore {
            connection: client.get_connection().unwrap(),
            url,
            suite: project.suite.clone(),
        };
        Some((store, tls))
    }

    fn suite_key(&self, name: &str) -> String {
        format!("deadheat:{{{}}}:{name}", self.suite)
    }

    fn run_key(&self, name: &str) -> String {
        format!("deadheat:{{{}:1:1}}:{name}", self.suite)
    }

    fn hash(&mut self, key: &str) -> HashMap<String, String> {
        self.connection.hgetall(key).unwrap()
    }

    fn plan(&mut self) -> Vec<String> {
        let key = self.run_key("plan");
        self.connection.lrange(key, 0, -1).unwrap()
    }
}

impl Drop for TestStore {
    fn drop(&mut self) {
        let pattern = format!("deadheat:{{{}*", self.suite);
        let keys: Vec<String> = match self.connection.scan_match(pattern) {
            Ok(keys) => keys.filter_map(Result::ok).collect(),
            Err(_) => return,
        };
        if !keys.is_empty() {
            let _: redis::RedisResult<()> = self.connection.del(keys);
        }
    }
}

fn stdout(output: &Output) -> &str {
    std::str::from_utf8(&output.stdout).unwrap()
}

fn stderr(output: &Output) -> &str {
    std::str::from_utf8(&output.stderr).unwrap()
}

/// What a pretended store does after its last answer.
#[derive(Clone, Copy)]
enum Then {
    Stall,
    Close,
    /// Sends a long answer, very slowly.
    Trickle,
}

/// The answer to what the client library sends on every new connection.
const CONNECTED: &str = "+OK\r\n+OK\r\n";
/// The answer to the question for the history of one file.
const NO_HISTORY: &str = "*1\r\n$-1\r\n*1\r\n$-1\r\n*1\r\n$-1\r\n*0\r\n$-1\r\n";

/// The answer to EXEC after a command that was refused.
const PREVIOUS_ERRORS: &str = "-EXECABORT Transaction discarded because of previous errors.\r\n";

/// The answers to MULTI, to the 8 commands that write the plan and to EXEC.
fn transaction(command: &str, exec: &str) -> String {
    format!("+OK\r\n{}{exec}", command.repeat(8))
}

/// Listens like a store, gives one of the answers to each request of one
/// connection and returns its address.
fn pretend_store(answers: &[&str], then: Then) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap().to_string();
    let answers: Vec<String> = answers.iter().map(ToString::to_string).collect();
    thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let receive = |stream: &mut TcpStream| stream.read(&mut vec![0; 65536]);
        for answer in answers {
            receive(&mut stream).unwrap();
            stream.write_all(answer.as_bytes()).unwrap();
        }
        receive(&mut stream).unwrap();
        match then {
            Then::Close => {}
            // Until the program ends.
            Then::Stall => while receive(&mut stream).is_ok_and(|size| size > 0) {},
            Then::Trickle => {
                let _ = stream.write_all(b"*100000\r\n");
                while stream.write_all(b"$-1\r\n").is_ok() {
                    thread::sleep(Duration::from_millis(200));
                }
            }
        }
    });
    address
}

#[test]
fn start_writes_the_plan_as_the_contract_says() {
    let files = [
        "test/a_test.exs",
        "test/deep/b_test.exs",
        "test/c_test.exs",
        "test/d_test.exs",
        "test/test_helper.exs",
        "test/.hidden_test.exs",
    ];
    let project = Project::new("plan", &files);
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    let suite_durations = store.suite_key("durations");
    let branch_durations = store.suite_key("branch:feature/x:durations");
    let (kinds, failed) = (
        store.suite_key("kinds"),
        store.suite_key("branch:feature/x:failed"),
    );
    let _: () = redis::pipe()
        // The branch's own duration of a wins. That of c cannot be read.
        .hset(&suite_durations, "test/a_test.exs", 1)
        .hset(&suite_durations, "test/deep/b_test.exs", 2000)
        .hset(&suite_durations, "test/c_test.exs", "junk")
        .hset(&suite_durations, "test/d_test.exs", b"\xff\xfe")
        .hset(&kinds, "test/c_test.exs", b"\xff")
        .hset(&branch_durations, "test/a_test.exs", 7000)
        .hset(&kinds, "test/a_test.exs", "async")
        .hset(&kinds, "test/deep/b_test.exs", "grouped")
        .sadd(&failed, "test/d_test.exs")
        .sadd(&failed, "test/deleted_test.exs")
        .sadd(&failed, b"test/caf\xe9_test.exs")
        .query(&mut store.connection)
        .unwrap();

    let output = project.start(&store.url, &[]);
    assert!(output.status.success(), "{}", stderr(&output));
    assert_eq!(stdout(&output), project.outputs("pull"));
    let expected = format!(
        "deadheat: planned run {} for 2 lanes
  files:   4, of which 1 in fixed shares and 2 without a recorded duration
  batches: 3, of which 1 failed-first
  split:   no file, as no lane time is known yet
",
        project.run_key()
    );
    assert_eq!(stderr(&output), expected);

    // The median of 2000 and 7000 is 4500. Every file weighs 100 more.
    assert_eq!(
        store.plan(),
        [
            r#"{"files":["test/d_test.exs"],"predicted_ms":4600,"failed_first":true}"#,
            r#"{"files":["test/a_test.exs"],"predicted_ms":7100,"failed_first":false}"#,
            r#"{"files":["test/c_test.exs"],"predicted_ms":4600,"failed_first":false}"#,
        ]
    );
    let shares = store.hash(&store.run_key("shares"));
    assert_eq!(shares.len(), 2);
    assert_eq!(
        shares["1"],
        r#"{"files":["test/deep/b_test.exs"],"predicted_ms":2100}"#
    );
    assert_eq!(shares["2"], r#"{"files":[],"predicted_ms":0}"#);

    let mut meta = store.hash(&store.run_key("meta"));
    let created: u64 = meta.remove("created").unwrap().parse().unwrap();
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    assert!(now.as_secs() - created < 60);
    let expected = [
        ("layout", "1"),
        ("split_ms", "30000"),
        ("suite", &project.suite),
        ("branch", "feature/x"),
        ("lanes", "2"),
        ("batches", "3"),
        ("files", "4"),
        // printf '%s\n' test/{a,c,d,deep/b}_test.exs | sha256sum
        (
            "files_sha256",
            "af4c43daf4f7ef4bb89ea8e6d55858f4a3728e1e37cce410be456137ba5a5125",
        ),
    ];
    let expected = expected.map(|(key, value)| (key.to_string(), value.to_string()));
    assert_eq!(meta, HashMap::from(expected));

    let next: String = store.connection.get(store.run_key("next")).unwrap();
    assert_eq!(next, "0");
    for name in ["meta", "plan", "shares", "next"] {
        let ttl: i64 = store.connection.ttl(store.run_key(name)).unwrap();
        assert!((604_700..=604_800).contains(&ttl), "{name} lives {ttl} s");
    }
}

#[test]
fn start_splits_a_long_sync_file_by_the_history_of_its_tests() {
    let names = ["back", "branch", "kind", "long", "short"];
    let files = names.map(|name| format!("test/{name}_test.exs"));
    let project = Project::new("split", &files.each_ref().map(String::as_str));
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    let kinds = store.suite_key("kinds");
    let suite_durations = store.suite_key("durations");
    let branch_durations = store.suite_key("branch:feature/x:durations");
    let of_suite = |name: &str| format!("tests:test/{name}_test.exs");
    let of_branch = |name: &str| format!("branch:feature/x:tests:test/{name}_test.exs");
    let mut pipe = redis::pipe();
    for name in names {
        let file = format!("test/{name}_test.exs");
        let kind = if name == "kind" { "async" } else { "sync" };
        pipe.hset(&kinds, &file, kind);
        pipe.hset(&suite_durations, &file, 1000);
    }
    let long = [("M test a", 20_000), ("M test b", 15_000)];
    let _: () = pipe
        .hset_multiple(store.suite_key(&of_suite("long")), &long)
        .hset(store.suite_key(&of_suite("long")), "M test c", "junk")
        // The branch knows one test better.
        .hset_multiple(store.suite_key(&of_suite("branch")), &long)
        .hset(store.suite_key(&of_suite("branch")), "M test b", 16_000)
        .hset(store.suite_key(&of_branch("branch")), "M test a", 30_000)
        // The branch found the file short.
        .hset_multiple(store.suite_key(&of_suite("back")), &long)
        .hset(&branch_durations, "test/back_test.exs", 2000)
        // Only sync files are split.
        .hset_multiple(store.suite_key(&of_suite("kind")), &long)
        .set(store.suite_key("lane_ms"), "[31000,29000]")
        .query(&mut store.connection)
        .unwrap();

    let output = project.start(&store.url, &[]);
    assert!(output.status.success(), "{}", stderr(&output));
    let report = stderr(&output);
    assert!(
        report.contains("5, of which 4 in fixed shares and 0 without")
            && report.contains("split:   2 files by test, expected lane time 30.0 s"),
        "{report}"
    );
    assert_eq!(
        store.plan(),
        [r#"{"files":["test/kind_test.exs"],"predicted_ms":1100,"failed_first":false}"#]
    );
    // 30100 for lane 1, 20100 and 16100 for lane 2, 15100 for lane 1. The lighter
    // lane 2 then gets the short files, of 2100 and 1100.
    let shares = store.hash(&store.run_key("shares"));
    assert_eq!(
        shares["1"],
        r#"{"files":[],"pieces":[{"file":"test/branch_test.exs","tests":["M test a"],"owner":true},{"file":"test/long_test.exs","tests":["M test b"],"owner":true}],"predicted_ms":45200}"#
    );
    assert_eq!(
        shares["2"],
        r#"{"files":["test/back_test.exs","test/short_test.exs"],"pieces":[{"file":"test/long_test.exs","tests":["M test a"],"owner":false},{"file":"test/branch_test.exs","tests":["M test b"],"owner":false}],"predicted_ms":39400}"#
    );
}

#[test]
fn start_splits_only_files_longer_than_the_lanes_took() {
    let by_42 = "1 file by test, expected lane time 42.0 s";
    let unknown = "no file, as no lane time is known yet";
    // What the lanes recorded, the setting, whether the long file is split and
    // what the summary says. This run has 2 lanes.
    for (lane_ms, setting, split, says) in [
        (Some("[40000,44000]"), "auto", true, by_42),
        // Lane 2 ran the long file and little else.
        (Some("[23000,61000]"), "auto", true, by_42),
        (Some("[22000,20000,61000,20000]"), "auto", true, by_42),
        (Some("[84000]"), "auto", true, by_42),
        (
            Some("[60000,60000]"),
            "auto",
            false,
            "0 files by test, expected lane time 60.0 s",
        ),
        (None, "auto", false, unknown),
        (Some("junk"), "auto", false, unknown),
        (Some("[40000,44000]"), "off", false, "off"),
    ] {
        let files = ["test/long_test.exs", "test/shorter_test.exs"];
        let project = Project::new("lane-time", &files);
        let Some(mut store) = TestStore::open(&project) else {
            return;
        };
        let long = [("M test a", 35_000), ("M test b", 25_000)];
        let shorter = [("M test a", 20_000), ("M test b", 15_000)];
        let mut pipe = redis::pipe();
        pipe.hset_multiple(store.suite_key("kinds"), &files.map(|file| (file, "sync")))
            .hset_multiple(store.suite_key("tests:test/long_test.exs"), &long)
            .hset_multiple(store.suite_key("tests:test/shorter_test.exs"), &shorter);
        if let Some(lane_ms) = lane_ms {
            pipe.set(store.suite_key("lane_ms"), lane_ms);
        }
        let _: () = pipe.query(&mut store.connection).unwrap();

        let output = project.start(&store.url, &["--split-tests", setting]);
        assert!(output.status.success(), "{}", stderr(&output));
        let report = stderr(&output);
        assert!(
            report.ends_with(&format!("\n  split:   {says}\n")),
            "{report}"
        );
        // The lanes go on recording the tests of long files.
        assert_eq!(store.hash(&store.run_key("meta"))["split_ms"], "30000");

        let shares = store.hash(&store.run_key("shares"));
        let of_shorter = r#""files":["test/shorter_test.exs"]"#;
        assert!(shares.values().any(|share| share.contains(of_shorter)));
        if split {
            let of_long = r#""pieces":[{"file":"test/long_test.exs""#;
            assert!(shares.values().all(|share| share.contains(of_long)));
        } else {
            assert_eq!(
                shares["1"],
                r#"{"files":["test/long_test.exs"],"predicted_ms":60100}"#
            );
        }
    }
}

#[test]
fn an_identical_second_start_changes_nothing() {
    let project = Project::new("twice", &["test/a_test.exs"]);
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    project.start(&store.url, &[]);
    let plan = store.plan();
    let _: () = store.connection.set(store.run_key("next"), 1).unwrap();

    // Another way to name the same files.
    let output = project.start(&store.url, &["test/a_*.exs"]);
    assert!(output.status.success());
    assert_eq!(stdout(&output), project.outputs("pull"));
    assert!(stderr(&output).contains("already planned by an identical start"));
    assert_eq!(store.plan(), plan);
    let next: String = store.connection.get(store.run_key("next")).unwrap();
    assert_eq!(next, "1");
}

#[test]
fn a_different_job_with_the_same_run_key_is_an_error() {
    let project = Project::new("clash", &["test/a_test.exs", "test/b_test.exs"]);
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    project.start(&store.url, &["test/a_test.exs"]);
    let plan = store.plan();
    let meta = store.hash(&store.run_key("meta"));

    let clash = |extra: &[&str], expected: &str| {
        let output = project.start(&store.url, extra);
        assert_eq!(output.status.code(), Some(1));
        assert_eq!(stdout(&output), "");
        let report = stderr(&output);
        assert!(report.contains(expected), "{report}");
        assert!(report.contains("Two different jobs"), "{report}");
        assert!(report.contains("--suite or DEADHEAT_SUITE"), "{report}");
        // Names nothing that is the same.
        assert_eq!(report.matches(" there, ").count(), 1, "{report}");
    };
    clash(&["--lanes=3", "test/a_test.exs"], "lanes: 2 there, 3 here");
    clash(
        &["--branch=main", "test/a_test.exs"],
        "branch: feature/x there, main here",
    );
    clash(
        &["test/b_test.exs"],
        "files: a list of 1 there, another list of 1 here",
    );
    assert_eq!(store.plan(), plan);
    assert_eq!(store.hash(&store.run_key("meta")), meta);

    let _: () = store
        .connection
        .hset(store.run_key("meta"), "layout", "2")
        .unwrap();
    let output = project.start(&store.url, &["test/a_test.exs"]);
    assert_eq!(output.status.code(), Some(1));
    assert!(stderr(&output).contains("layout: 2 there, 1 here"));
}

#[test]
fn nothing_left_under_the_run_key_survives_a_start() {
    let project = Project::new("leftovers", &["test/a_test.exs"]);
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    let _: () = redis::pipe()
        .rpush(store.run_key("plan"), "old")
        .hset(store.run_key("shares"), "9", "old")
        .set(store.run_key("next"), 5)
        .hset(store.run_key("holders"), "0", "1")
        .hset(store.run_key("lane_ms"), "3", "1000")
        // Of another type than it should have.
        .set(store.run_key("done"), "old")
        .query(&mut store.connection)
        .unwrap();
    let output = project.start(&store.url, &[]);
    assert!(output.status.success(), "{}", stderr(&output));
    assert_eq!(
        store.plan(),
        [r#"{"files":["test/a_test.exs"],"predicted_ms":1100,"failed_first":false}"#]
    );
    assert_eq!(store.hash(&store.run_key("shares")).len(), 2);
    let next: String = store.connection.get(store.run_key("next")).unwrap();
    assert_eq!(next, "0");
    for name in ["holders", "done", "lane_ms"] {
        let exists: bool = store.connection.exists(store.run_key(name)).unwrap();
        assert!(!exists, "{name}");
    }
}

#[test]
fn racing_starts_write_one_plan() {
    let project = Project::new("race", &["test/a_test.exs", "test/b_test.exs"]);
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    let url = store.url.clone();
    // Two jobs, each started six times. The files show whose plan was written.
    let files = ["test/a_test.exs", "test/b_test.exs"];
    let children = (0..12).map(|i| {
        let suite = project.suite.as_str();
        let args = ["start", "--lanes=2", "--run-id=1", "--branch=b", "--suite"];
        let rest = [suite, "--redis-url", &url, files[i % 2]];
        let mut command = project.command(&[&args[..], &rest[..]].concat());
        command.stdout(Stdio::piped()).stderr(Stdio::piped());
        (files[i % 2], command.spawn().unwrap())
    });
    let children: Vec<_> = children.collect();

    let mut writers = Vec::new();
    let mut accepted = Vec::new();
    for (file, child) in children {
        let output = child.wait_with_output().unwrap();
        if stderr(&output).contains("planned run") {
            writers.push(file);
        }
        if output.status.success() {
            assert_eq!(stdout(&output), project.outputs("pull"));
            accepted.push(file);
        } else {
            assert!(stderr(&output).contains("Two different jobs"));
        }
    }
    assert_eq!(writers.len(), 1);
    assert_eq!(accepted, [writers[0]; 6]);
    let plan = store.plan();
    assert_eq!(plan.len(), 1);
    assert!(plan[0].contains(writers[0]), "{plan:?}");
}

#[test]
fn check_fails_until_everything_is_done() {
    let project = Project::new("check", &["test/a_test.exs"]);
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    let output = project.check(&store.url);
    assert_eq!(output.status.code(), Some(1));
    assert!(stderr(&output).contains("was not found or has expired"));

    project.start(&store.url, &[]);
    let holders = store.run_key("holders");
    let _: () = store.connection.hset(holders, "0", "2").unwrap();
    let output = project.check(&store.url);
    assert_eq!(output.status.code(), Some(1));
    let report = stderr(&output);
    assert!(
        report.contains("batch 0, claimed by lane 2 but never finished:\n    test/a_test.exs"),
        "{report}"
    );
    assert!(report.contains("share of lane 1"), "{report}");

    let done = [("b0", "failed"), ("s1", "passed"), ("s2", "passed")];
    let done_key = store.run_key("done");
    let _: () = store.connection.hset_multiple(&done_key, &done).unwrap();
    let output = project.check(&store.url);
    assert_eq!(output.status.code(), Some(1));
    let report = stderr(&output);
    assert!(
        report.contains("batch 0, failed in lane 2:\n    test/a_test.exs"),
        "{report}"
    );
    let hint = "again repeats its failed and unfinished batches";
    assert!(report.contains(hint), "{report}");

    let _: () = store.connection.hset(&done_key, "b0", "passed").unwrap();
    let output = project.check(&store.url);
    assert_eq!(output.status.code(), Some(0));
    assert!(stderr(&output).contains("is complete: 1 batch and 2 fixed shares passed"));
}

#[test]
fn a_run_without_test_files_is_an_error() {
    let project = Project::new("empty", &["other/x.txt", "test/a_test.exs"]);
    std::fs::write(project.root.join("empty"), "\n").unwrap();
    std::fs::write(project.root.join("gone"), "test/gone_test.exs\n").unwrap();
    let below = project.root.join("other");
    // Without a store and with one that would refuse the connection.
    for store in [&[][..], &["--redis-url=redis://127.0.0.1:1", "--branch=b"]] {
        for (directory, args, expected) in [
            // The wrong directory.
            (
                &below,
                &[][..],
                &[
                    "no file matches the pattern \"test/**/*_test.exs\"",
                    below.to_str().unwrap(),
                ][..],
            ),
            (
                &project.root,
                &["test/*_test.exs", "test/{b,c}_test.exs"],
                &["\"test/{b,c}_test.exs\""],
            ),
            (&project.root, &["--files-from=empty"], &["no test files"]),
            (
                &project.root,
                &["--files-from=gone"],
                &["\"test/gone_test.exs\" in the file list is not a file"],
            ),
        ] {
            let start = ["start", "--lanes=2", "--run-id=1"];
            let output = project
                .command(&[&start[..], store, args].concat())
                .current_dir(directory)
                .output()
                .unwrap();
            assert_eq!(output.status.code(), Some(1), "{}", stderr(&output));
            assert_eq!(stdout(&output), "");
            for expected in expected {
                assert!(stderr(&output).contains(expected), "{}", stderr(&output));
            }
        }
    }
}

#[test]
fn start_without_a_store_is_static() {
    let project = Project::new("static", &["test/a_test.exs"]);
    let github_output = project.root.join("output");
    // Another step left out the newline.
    std::fs::write(&github_output, "before=1").unwrap();
    let args = [
        "start",
        "--lanes=2",
        "--run-id=1",
        "--suite",
        &project.suite,
    ];
    let output = project
        .command(&args)
        .env("GITHUB_OUTPUT", &github_output)
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(stdout(&output), project.outputs("static"));
    let appended = std::fs::read_to_string(&github_output).unwrap();
    assert_eq!(appended, format!("before=1\n{}", project.outputs("static")));

    // Nothing is added when the newline is there.
    let mut again = project.command(&args);
    again.env("GITHUB_OUTPUT", &github_output).output().unwrap();
    let appended = std::fs::read_to_string(&github_output).unwrap();
    let outputs = project.outputs("static");
    assert_eq!(appended, format!("before=1\n{outputs}{outputs}"));

    let check = project.command(&["check", "--mode=static"]).output();
    let check = check.unwrap();
    assert_eq!(check.status.code(), Some(0));
    assert!(stderr(&check).contains("NOTHING WAS VERIFIED"));
}

#[test]
fn a_store_that_is_down_makes_start_static_and_check_fail() {
    let project = Project::new("down", &["test/a_test.exs"]);
    // Port 1 refuses connections.
    let url = "redis://127.0.0.1:1";
    let output = project.start(url, &[]);
    assert!(output.status.success());
    assert_eq!(stdout(&output), project.outputs("static"));
    assert!(stderr(&output).contains("cannot connect to the store at 127.0.0.1:1"));
    assert_eq!(project.check(url).status.code(), Some(1));
}

#[test]
fn a_store_that_never_answers_makes_start_static_after_5_seconds() {
    let project = Project::new("silent", &["test/a_test.exs"]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("redis://{}", listener.local_addr().unwrap());
    let began = Instant::now();
    let output = project.start(&url, &[]);
    assert!(output.status.success());
    assert_eq!(stdout(&output), project.outputs("static"));
    assert!(stderr(&output).contains("did not answer within 5 seconds"));
    assert!(began.elapsed() < Duration::from_secs(7));
}

#[test]
fn a_store_that_stalls_is_given_up_after_10_seconds() {
    let project = Project::new("stall", &["test/a_test.exs"]);
    let start = |url: &str| project.start(url, &[]);
    let check = |url: &str| project.check(url);
    type Run<'a> = &'a (dyn Fn(&str) -> Output + Sync);
    let cases: [(Run, &[&str], Then, u64); 8] = [
        // Before the connection is ready to use.
        (&start, &[], Then::Stall, 5),
        // At the history, then at WATCH, at the look at `meta` and at EXEC.
        (&start, &[CONNECTED], Then::Stall, 10),
        (&start, &[CONNECTED, NO_HISTORY], Then::Stall, 10),
        (&start, &[CONNECTED, NO_HISTORY, "+OK\r\n"], Then::Stall, 10),
        (
            &start,
            &[CONNECTED, NO_HISTORY, "+OK\r\n", "*0\r\n"],
            Then::Stall,
            10,
        ),
        // Never silent for long, but never done.
        (&start, &[CONNECTED], Then::Trickle, 10),
        (&check, &[CONNECTED], Then::Stall, 10),
        (&check, &[CONNECTED], Then::Trickle, 10),
    ];
    thread::scope(|scope| {
        for (index, (run, answers, then, limit)) in cases.into_iter().enumerate() {
            let project = &project;
            scope.spawn(move || {
                let url = format!("redis://{}", pretend_store(answers, then));
                let began = Instant::now();
                let output = run(&url);
                let took = began.elapsed();
                let report = stderr(&output);
                let expected = format!("did not answer within {limit} seconds");
                assert!(report.contains(&expected), "{index}: {report}");
                let limit = Duration::from_secs(limit);
                assert!(took >= limit && took < limit + Duration::from_secs(2));
                // The last two are check.
                if index < 6 {
                    assert!(output.status.success());
                    assert_eq!(stdout(&output), project.outputs("static"));
                } else {
                    assert_eq!(output.status.code(), Some(1));
                }
            });
        }
    });
}

#[test]
fn a_store_that_drops_the_connection_makes_start_static() {
    let project = Project::new("drop", &["test/a_test.exs"]);
    for answers in [
        &[][..],
        &[CONNECTED],
        &[CONNECTED, "*1\r\n$5\r\n12"],
        &[CONNECTED, NO_HISTORY, "+OK\r\n", "*0\r\n"],
    ] {
        let url = format!("redis://{}", pretend_store(answers, Then::Close));
        let output = project.start(&url, &[]);
        assert!(output.status.success(), "{}", stderr(&output));
        assert_eq!(stdout(&output), project.outputs("static"));
    }
}

#[test]
fn a_store_that_is_busy_makes_start_static_and_check_fail() {
    let project = Project::new("busy", &["test/a_test.exs"]);
    for busy in [
        "LOADING Valkey is loading the dataset in memory",
        "BUSY Valkey is busy running a script.",
        "TRYAGAIN Multiple keys request during rehashing of slot",
        "CLUSTERDOWN The cluster is down",
        "MASTERDOWN Link with MASTER is down",
    ] {
        let line = format!("-{busy}\r\n");
        let start = |credentials: &str, database: &str, answers: &[&str]| {
            let address = pretend_store(answers, Then::Stall);
            let url = format!("redis://{credentials}{address}{database}");
            let output = project.start(&url, &[]);
            let report = stderr(&output);
            assert!(output.status.success(), "{report}");
            assert_eq!(stdout(&output), project.outputs("static"));
            assert!(report.contains("the store is busy for now"), "{report}");
            report.to_string()
        };
        let write_plan = |answer: &str| {
            let answers = [CONNECTED, NO_HISTORY, "+OK\r\n", "*0\r\n", answer];
            start("", "", &answers)
        };
        for report in [
            // At AUTH, at the history, at WATCH and at the look at `meta`.
            start(":secret@", "", &[&format!("{line}{CONNECTED}")]),
            start("", "", &[CONNECTED, &line.repeat(5)]),
            start("", "", &[CONNECTED, NO_HISTORY, &line]),
            start("", "", &[CONNECTED, NO_HISTORY, "+OK\r\n", &line]),
            // At every command in the transaction, and at EXEC alone: as a
            // store really answers, and bare.
            write_plan(&transaction(&line, PREVIOUS_ERRORS)),
            write_plan(&transaction(
                "+QUEUED\r\n",
                &format!("-EXECABORT Transaction discarded because of: {busy}\r\n"),
            )),
            write_plan(&transaction("+QUEUED\r\n", &line)),
        ] {
            assert!(report.contains(busy), "{report}");
        }
        if busy.starts_with("BUSY") {
            // At SELECT, where the client library drops the code.
            let report = start("", "/1", &[&format!("{line}{CONNECTED}")]);
            assert!(report.contains("Valkey is busy running"), "{report}");
        }

        // At all five reads of check, and at the last alone. It sends no EXEC.
        for answers in [line.repeat(5), format!("{}{line}", "*0\r\n".repeat(4))] {
            let address = pretend_store(&[CONNECTED, &answers], Then::Stall);
            let output = project.check(&format!("redis://{address}"));
            assert_eq!(output.status.code(), Some(1));
            let report = stderr(&output);
            assert!(report.contains("the store is busy for now"), "{report}");
            assert!(report.contains(busy), "{report}");
            assert!(!report.contains("a mistake in the setup"), "{report}");
        }
    }
}

#[test]
fn a_store_that_refuses_makes_start_fail() {
    let project = Project::new("refuse", &["test/a_test.exs"]);
    let no_auth = "-NOAUTH Authentication required.\r\n";
    let read_only = "-READONLY You can't write against a read only replica.\r\n";
    let at_exec = |answer: &str| transaction("+QUEUED\r\n", answer);
    fn write_plan(answer: &str) -> [&str; 5] {
        [CONNECTED, NO_HISTORY, "+OK\r\n", "*0\r\n", answer]
    }
    for (credentials, database, answers, expected) in [
        (
            ":wrong@",
            "",
            &["-WRONGPASS invalid password\r\n+OK\r\n+OK\r\n"][..],
            "WRONGPASS invalid password",
        ),
        (
            "",
            "",
            &[&no_auth.repeat(2), &no_auth.repeat(5)],
            "NOAUTH Authentication required.",
        ),
        (
            "",
            "/99",
            &["-ERR DB index is out of range\r\n+OK\r\n+OK\r\n"],
            "ERR DB index is out of range",
        ),
        // At every command in the transaction, then at EXEC alone.
        (
            "",
            "",
            &write_plan(&transaction(read_only, PREVIOUS_ERRORS)),
            "READONLY You can't write against a read only replica.",
        ),
        (
            "",
            "",
            &write_plan(&at_exec(read_only)),
            "READONLY You can't write against a read only replica.",
        ),
        (
            "",
            "",
            &write_plan(&at_exec(
                "-EXECABORT Transaction discarded because of: READONLY replica\r\n",
            )),
            "EXECABORT Transaction discarded because of: READONLY replica",
        ),
        (
            "",
            "",
            &write_plan(&at_exec("-OOM command not allowed\r\n")),
            "OOM command not allowed",
        ),
        // At a command while EXEC runs it.
        (
            "",
            "",
            &write_plan(&at_exec("*2\r\n:0\r\n-NOPERM no permissions\r\n")),
            "NOPERM no permissions",
        ),
        // Not a store at all.
        ("", "", &["HTTP/1.1 400 Bad Request\r\n\r\n"], ""),
    ] {
        let address = pretend_store(answers, Then::Stall);
        let url = format!("redis://{credentials}{address}{database}");
        let output = project.start(&url, &[]);
        let report = stderr(&output);
        assert_eq!(output.status.code(), Some(1), "{report}");
        assert_eq!(stdout(&output), "");
        let expected = format!("the store answered with an error: {expected}");
        assert!(report.contains(&expected), "{report}");
        assert!(report.contains("a mistake in the setup"), "{report}");
    }
}

#[test]
fn a_history_key_of_the_wrong_type_makes_start_fail() {
    let project = Project::new("type", &["test/a_test.exs"]);
    let Some(mut store) = TestStore::open(&project) else {
        return;
    };
    let durations = store.suite_key("durations");
    let _: () = store.connection.set(durations, "text").unwrap();
    let output = project.start(&store.url, &[]);
    assert_eq!(output.status.code(), Some(1));
    assert!(stderr(&output).contains("answered with an error: WRONGTYPE"));
}

#[test]
fn help_and_version_go_to_standard_output() {
    let project = Project::new("help", &[]);
    for (flag, expected) in [
        ("--help", "usage: deadheat start"),
        ("-h", "usage: deadheat start"),
        ("--version", concat!("deadheat ", env!("CARGO_PKG_VERSION"))),
    ] {
        let output = project.command(&[flag]).output().unwrap();
        assert_eq!(output.status.code(), Some(0));
        assert!(stdout(&output).starts_with(expected));
        assert_eq!(stderr(&output), "");
    }
}

#[test]
fn a_store_url_that_the_lanes_refuse_is_a_usage_error() {
    let project = Project::new("url", &["test/a_test.exs"]);
    for (url, expected) in [
        ("secret:6379", "must start with redis://"),
        ("http://:secret@store", "must start with redis://"),
        ("unix:///run/secret.sock", "cannot use a unix socket"),
        ("redis+tls://:secret@store", "must start with redis://"),
        ("rediss://:sec#ret@store", "must be percent-encoded"),
        ("redis://:secret@store/x", "the database must be a number"),
        ("redis://:sec#ret@store", "must be percent-encoded"),
    ] {
        for output in [project.start(url, &[]), project.check(url)] {
            let report = stderr(&output);
            assert_eq!(output.status.code(), Some(2), "{report}");
            assert_eq!(stdout(&output), "");
            assert!(report.contains(expected), "{report}");
            assert!(!report.contains("ret@"), "{report}");
            assert!(!report.contains("secret"), "{report}");
        }
    }
}

#[test]
fn usage_errors_exit_with_2() {
    let project = Project::new("usage", &["test/a_test.exs"]);
    let store_urls = ["http://store", "rediss://store/x"];
    for output in store_urls
        .map(|url| project.start(url, &[]))
        .into_iter()
        .chain([project.start("redis://127.0.0.1:1", &["test/{a,b_test.exs"])])
        .chain([project.command(&["start"]).output().unwrap()])
    {
        assert_eq!(output.status.code(), Some(2), "{}", stderr(&output));
        assert_eq!(stdout(&output), "");
        assert!(stderr(&output).contains("usage: deadheat start"));
    }
}

/// Another address for a server on this machine, which is on `port` of 127.0.0.1.
/// Forwards connections until the program ends.
fn forward(address: &str, port: u16) -> std::io::Result<u16> {
    let listener = TcpListener::bind((address, 0))?;
    let new_port = listener.local_addr()?.port();
    thread::spawn(move || {
        for client in listener.incoming() {
            let client = client.unwrap();
            let server = TcpStream::connect(("127.0.0.1", port)).unwrap();
            for (mut from, mut to) in [
                (client.try_clone().unwrap(), server.try_clone().unwrap()),
                (server, client),
            ] {
                thread::spawn(move || {
                    let _ = std::io::copy(&mut from, &mut to);
                    let _ = to.shutdown(std::net::Shutdown::Both);
                });
            }
        }
    });
    Ok(new_port)
}

#[test]
fn start_and_check_work_over_tls() {
    let mut project = Project::new("tls", &["test/a_test.exs"]);
    let Some((mut store, tls)) = TestStore::open_tls(&project) else {
        return;
    };
    project.trust(&tls);
    let port = tls.port;
    let mut urls = vec![
        store.url.clone(),
        format!("VALKEYS://LOCALHOST:{port}"),
        format!("rediss://127.0.0.1:{port}/0"),
    ];
    // Not every machine has IPv6.
    if let Ok(port) = forward("::1", port) {
        urls.push(format!("rediss://[::1]:{port}"));
    }
    for url in &urls {
        let output = project.start(url, &[]);
        assert!(output.status.success(), "{url}: {}", stderr(&output));
        assert_eq!(stdout(&output), project.outputs("pull"), "{url}");
    }
    assert_eq!(store.plan().len(), 1);
    assert_eq!(project.check(&store.url).status.code(), Some(1));

    let done = [("b0", "passed"), ("s1", "passed"), ("s2", "passed")];
    let done_key = store.run_key("done");
    let _: () = store.connection.hset_multiple(&done_key, &done).unwrap();
    for url in &urls {
        let output = project.check(url);
        assert_eq!(output.status.code(), Some(0), "{url}: {}", stderr(&output));
    }
}

#[test]
fn a_tls_store_that_cannot_prove_who_it_is_makes_start_fail() {
    let mut project = Project::new("tls-proof", &["test/a_test.exs"]);
    let Some(tls) = TestTls::from_env(&project) else {
        return;
    };
    let fails = |project: &Project, host: &str, port: u16, expected: &str| {
        let url = format!("rediss://someone:secret@{host}:{port}");
        for output in [project.start(&url, &[]), project.check(&url)] {
            let report = stderr(&output);
            assert_eq!(output.status.code(), Some(1), "{report}");
            assert_eq!(stdout(&output), "");
            let expected =
                format!("cannot make a TLS connection to the store at {host}:{port}: {expected}");
            assert!(report.contains(&expected), "{report}");
            assert!(!report.contains("secret"), "{report}");
        }
    };
    let untrusted = "its certificate is not signed by an authority that this machine trusts";
    fails(&project, "localhost", tls.port, untrusted);

    project.trust(&tls);
    let other_port = forward("127.0.0.2", tls.port).unwrap();
    let other_name = "its certificate is not valid for this host name";
    fails(&project, "127.0.0.2", other_port, other_name);
}

#[test]
fn a_login_refused_over_tls_is_not_a_tls_failure() {
    let mut project = Project::new("tls-login", &["test/a_test.exs"]);
    let Some(tls) = TestTls::from_env(&project) else {
        return;
    };
    project.trust(&tls);
    let url = format!("rediss://someone:secret@localhost:{}", tls.port);
    let output = project.start(&url, &[]);
    let report = stderr(&output);
    assert_eq!(output.status.code(), Some(1), "{report}");
    assert!(report.contains("WRONGPASS"), "{report}");
    assert!(!report.contains("TLS"), "{report}");
    assert!(!report.contains("secret"), "{report}");
}

#[test]
fn a_plain_url_for_a_tls_store_is_static_and_says_why() {
    let project = Project::new("tls-plain", &["test/a_test.exs"]);
    let Some(tls) = TestTls::from_env(&project) else {
        return;
    };
    let url = format!("redis://:secret@localhost:{}", tls.port);
    let began = Instant::now();
    let output = project.start(&url, &[]);
    let report = stderr(&output);
    assert!(began.elapsed() < Duration::from_secs(7));
    assert!(output.status.success(), "{report}");
    assert_eq!(stdout(&output), project.outputs("static"));
    assert!(report.contains("its URL starts with rediss://"), "{report}");
    assert!(!report.contains("secret"), "{report}");
    assert_eq!(project.check(&url).status.code(), Some(1));
}

#[test]
fn a_tls_url_for_a_plain_store_fails_or_is_static_after_5_seconds() {
    let project = Project::new("plain-tls", &["test/a_test.exs"]);
    // What answers in plain text was reached, so this is no outage.
    let address = pretend_store(&["-ERR unknown command\r\n"], Then::Close);
    let output = project.start(&format!("rediss://:secret@{address}"), &[]);
    let report = stderr(&output);
    assert_eq!(output.status.code(), Some(1), "{report}");
    assert_eq!(stdout(&output), "");
    assert!(report.contains("does not speak TLS"), "{report}");
    assert!(!report.contains("secret"), "{report}");

    // A real store waits for more, which looks like any store that hangs.
    let mut addresses = vec![pretend_store(&[], Then::Stall)];
    if let Ok(url) = std::env::var("DEADHEAT_TEST_REDIS_URL") {
        let address = url.split_once("://").unwrap().1;
        addresses.push(address.split('/').next().unwrap().to_string());
    }
    for address in addresses {
        let began = Instant::now();
        let output = project.start(&format!("rediss://:secret@{address}"), &[]);
        let report = stderr(&output);
        assert!(began.elapsed() < Duration::from_secs(7));
        assert!(output.status.success(), "{report}");
        assert_eq!(stdout(&output), project.outputs("static"));
        assert!(
            report.contains("did not answer within 5 seconds"),
            "{report}"
        );
        assert!(report.contains("does it speak TLS?"), "{report}");
        assert!(!report.contains("secret"), "{report}");
    }
}
