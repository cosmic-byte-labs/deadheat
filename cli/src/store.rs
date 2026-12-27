//! The Redis side of the contract in `docs/store.md`.

use std::collections::{HashMap, HashSet};
use std::num::NonZeroU16;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use redis::Commands;

use crate::error::{Error, is_outage, tls_failure};
use crate::planner::{File, Kind, Plan, SPLIT_FLOOR_MS};
use crate::url;

pub const LAYOUT: &str = "1";

/// How long to wait for a connection that is ready to use.
const CONNECT_LIMIT: Duration = Duration::from_secs(5);

/// How long everything done with the store may take, connecting included.
const LIMIT: Duration = Duration::from_secs(10);

const RUN_LIFETIME_SECONDS: u32 = 604_800;

pub struct Store {
    connection: redis::Connection,
}

/// What earlier runs recorded.
pub struct History {
    /// This run's files.
    pub files: Vec<File>,
    pub failed: HashSet<String>,
    /// How long each lane of the last complete run took, or nothing.
    pub lane_ms: Vec<u32>,
}

pub struct NewRun<'a> {
    pub run_key: &'a str,
    pub suite: &'a str,
    pub branch: &'a str,
    pub lanes: NonZeroU16,
    pub files: usize,
    pub files_sha256: &'a str,
}

impl NewRun<'_> {
    /// The part of `meta` that is the same for every start of one run.
    pub fn identity(&self) -> [(&'static str, String); 5] {
        [
            ("layout", LAYOUT.to_string()),
            ("suite", self.suite.to_string()),
            ("branch", self.branch.to_string()),
            ("lanes", self.lanes.to_string()),
            ("files_sha256", self.files_sha256.to_string()),
        ]
    }
}

/// The run keys as they are in the store.
#[derive(Debug, Default)]
pub struct Run {
    pub meta: HashMap<String, String>,
    pub plan: Vec<String>,
    pub shares: HashMap<String, String>,
    pub holders: HashMap<String, String>,
    pub done: HashMap<String, String>,
}

pub enum Written {
    New,
    /// The run was already planned. Holds its `meta`.
    Existing(HashMap<String, String>),
}

/// Runs `work` on a connection to the store. Gives up when there is no
/// connection after 5 seconds or no result 10 seconds after the call, and then
/// leaves the work behind: the process is about to end.
///
/// A URL that can never work is a usage error, so that a typing mistake does
/// not pass for a store that is down.
pub fn with_store<T: Send + 'static>(
    url: &str,
    work: impl FnOnce(&mut Store) -> Result<T, Error> + Send + 'static,
) -> Result<T, Error> {
    let info = url::connection_info(url).map_err(Error::Usage)?;
    let client = redis::Client::open(info).map_err(|e| Error::Usage(e.to_string()))?;
    let address = match client.get_connection_info().addr() {
        redis::ConnectionAddr::Tcp(host, port)
        | redis::ConnectionAddr::TcpTls { host, port, .. }
            if host.contains(':') =>
        {
            format!("[{host}]:{port}")
        }
        address => address.to_string(),
    };
    let tls = matches!(
        client.get_connection_info().addr(),
        redis::ConnectionAddr::TcpTls { .. }
    );
    let silent = |limit: Duration, hint: &str| {
        let seconds = limit.as_secs();
        Error::Store(format!(
            "the store at {address} did not answer within {seconds} seconds{hint}"
        ))
    };

    // The client's timeouts cover neither the name lookup nor the handshake,
    // and start again for every address of the host and for every answer.
    // Waiting for a thread bounds the whole of it.
    let began = Instant::now();
    let (connected, connection) = mpsc::channel();
    let (finished, result) = mpsc::channel();
    thread::spawn(move || {
        // Sending fails only when the wait below is over.
        match client.get_connection_with_timeout(CONNECT_LIMIT) {
            Ok(connection) => {
                let _ = connected.send(Ok(()));
                let _ = finished.send(work(&mut Store { connection }));
            }
            Err(error) => {
                let _ = connected.send(Err(error));
            }
        }
    });

    connection
        .recv_timeout(CONNECT_LIMIT)
        .map_err(|_| {
            // Such a store may take the start of TLS for a command without an end.
            let hint = " (does it speak TLS? If not, its URL starts with redis://)";
            silent(CONNECT_LIMIT, if tls { hint } else { "" })
        })?
        .map_err(|e| {
            if let Some(reason) = tls_failure(&e) {
                Error::Failed(format!(
                    "cannot make a TLS connection to the store at {address}: {reason}\n  \
                     This is a mistake in the setup, not an outage: check the store's URL and \
                     certificate, and the certificates that this machine trusts."
                ))
            } else if is_outage(&e) {
                let dropped = e.is_connection_dropped() && !e.is_connection_refusal();
                let hint = match (dropped, tls) {
                    (true, false) => " (does it want TLS? Then its URL starts with rediss://)",
                    _ => "",
                };
                Error::Store(format!(
                    "cannot connect to the store at {address}: {e}{hint}"
                ))
            } else {
                e.into()
            }
        })?;
    result
        .recv_timeout(LIMIT.saturating_sub(began.elapsed()))
        .map_err(|_| silent(LIMIT, ""))?
}

impl Store {
    /// `paths` must not be empty: HMGET needs at least one field.
    pub fn history(
        &mut self,
        suite: &str,
        branch: &str,
        paths: Vec<String>,
    ) -> Result<History, Error> {
        let prefix = format!("deadheat:{{{suite}}}");
        // As bytes, because whatever cannot be read counts as not recorded.
        type Bytes = Vec<u8>;
        type Column = Vec<Option<Bytes>>;
        type Answers = (Column, Column, Column, Vec<Bytes>, Option<Bytes>);
        let (on_branch, on_suite, kinds, failed, lane_ms): Answers = redis::pipe()
            .hmget(format!("{prefix}:branch:{branch}:durations"), &paths)
            .hmget(format!("{prefix}:durations"), &paths)
            .hmget(format!("{prefix}:kinds"), &paths)
            .smembers(format!("{prefix}:branch:{branch}:failed"))
            .get(format!("{prefix}:lane_ms"))
            .query(&mut self.connection)?;

        let mut files: Vec<File> = paths
            .into_iter()
            .zip(on_branch.iter().zip(&on_suite))
            .zip(&kinds)
            .map(|((path, (on_branch, on_suite)), kind)| File {
                path,
                duration_ms: duration(on_branch.as_deref())
                    .or_else(|| duration(on_suite.as_deref())),
                kind: match kind.as_deref() {
                    Some(b"async") => Some(Kind::Async),
                    Some(b"sync") => Some(Kind::Sync),
                    Some(b"grouped") => Some(Kind::Grouped),
                    _ => None,
                },
                tests: Vec::new(),
            })
            .collect();

        let sync = files.iter_mut().zip(&on_branch);
        let sync: Vec<_> = sync
            .filter(|(file, _)| file.kind == Some(Kind::Sync))
            .collect();
        if !sync.is_empty() {
            let mut pipe = redis::pipe();
            for (file, _) in &sync {
                pipe.hgetall(format!("{prefix}:branch:{branch}:tests:{}", file.path));
                pipe.hgetall(format!("{prefix}:tests:{}", file.path));
            }
            let tests: Vec<HashMap<Bytes, Bytes>> = pipe.query(&mut self.connection)?;
            let mut tests = tests.into_iter();
            for (file, on_branch) in sync {
                let branch_tests = tests.next().unwrap_or_default();
                let suite_tests = tests.next().unwrap_or_default();
                // The branch last ran the file whole, and found it short.
                if !branch_tests.is_empty() || on_branch.is_none() {
                    file.tests = test_durations(suite_tests, branch_tests);
                }
            }
        }

        let failed = failed.into_iter().map(String::from_utf8);
        let lane_ms = lane_ms.and_then(|json| serde_json::from_slice(&json).ok());
        Ok(History {
            files,
            failed: failed.filter_map(Result::ok).collect(),
            lane_ms: lane_ms.unwrap_or_default(),
        })
    }

    /// Writes the plan unless the run exists. WATCH makes this safe against
    /// another start with the same run key: when `meta` appears between the
    /// look and EXEC, EXEC does nothing and the second look finds the run.
    pub fn write_plan(&mut self, run: &NewRun, plan: &Plan) -> Result<Written, Error> {
        let batches = plan.batches.iter().map(to_json);
        let batches = batches.collect::<Result<Vec<_>, _>>()?;
        let shares = (1..).zip(&plan.shares);
        let shares = shares
            .map(|(lane, share): (u16, _)| Ok((lane, to_json(share)?)))
            .collect::<Result<Vec<_>, Error>>()?;
        let created = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |since| since.as_secs());
        let mut meta = Vec::from(run.identity());
        meta.extend([
            ("batches", batches.len().to_string()),
            ("files", run.files.to_string()),
            ("split_ms", SPLIT_FLOOR_MS.to_string()),
            ("created", created.to_string()),
        ]);

        let names = [
            "meta", "plan", "shares", "next", "holders", "done", "lane_ms",
        ];
        let keys = names.map(|name| run_name(run.run_key, name));
        let [meta_key, plan_key, shares_key, next_key, ..] = &keys;
        let lifetime = i64::from(RUN_LIFETIME_SECONDS);

        // MULTI and EXEC are sent like any other command. The client library's
        // own transactions drop an error that is the answer to EXEC.
        let mut pipe = redis::pipe();
        pipe.cmd("MULTI").ignore();
        // Without `meta` the rest is left over from something else.
        pipe.del(&keys).ignore();
        pipe.hset_multiple(meta_key, &meta).ignore();
        pipe.expire(meta_key, lifetime).ignore();
        // RPUSH needs at least one element. No key reads as an empty list.
        if !batches.is_empty() {
            pipe.rpush(plan_key, &batches).ignore();
            pipe.expire(plan_key, lifetime).ignore();
        }
        pipe.hset_multiple(shares_key, &shares).ignore();
        pipe.expire(shares_key, lifetime).ignore();
        pipe.set_ex(next_key, 0, RUN_LIFETIME_SECONDS.into())
            .ignore();
        pipe.cmd("EXEC");

        loop {
            redis::cmd("WATCH")
                .arg(meta_key)
                .exec(&mut self.connection)?;
            let existing: HashMap<String, String> = self.connection.hgetall(meta_key)?;
            if !existing.is_empty() {
                return Ok(Written::Existing(existing));
            }
            // Nil when `meta` has changed since WATCH.
            let (done,): (Option<()>,) = pipe.query(&mut self.connection)?;
            if done.is_some() {
                return Ok(Written::New);
            }
        }
    }

    /// The run, or `None` when it was never planned or has expired.
    ///
    /// Not a snapshot, as lanes may still be writing. None is needed: `meta`,
    /// `plan` and `shares` are written together and never change, and `done`,
    /// read in one command, decides whether the run passed. It is read before `holders`, so
    /// that the lane of every finished batch is known.
    pub fn run(&mut self, run_key: &str) -> Result<Option<Run>, Error> {
        let (meta, plan, shares, done, holders): (HashMap<String, String>, _, _, _, _) =
            redis::pipe()
                .hgetall(run_name(run_key, "meta"))
                .lrange(run_name(run_key, "plan"), 0, -1)
                .hgetall(run_name(run_key, "shares"))
                .hgetall(run_name(run_key, "done"))
                .hgetall(run_name(run_key, "holders"))
                .query(&mut self.connection)?;
        if meta.is_empty() {
            return Ok(None);
        }
        Ok(Some(Run {
            meta,
            plan,
            shares,
            holders,
            done,
        }))
    }
}

fn run_name(run_key: &str, name: &str) -> String {
    format!("deadheat:{{{run_key}}}:{name}")
}

/// What the tests of a file took: what its branch recorded, else what the suite did.
/// A run of the branch with a failure records only some of the tests.
fn test_durations(
    mut tests: HashMap<Vec<u8>, Vec<u8>>,
    of_branch: HashMap<Vec<u8>, Vec<u8>>,
) -> Vec<(String, u32)> {
    tests.extend(of_branch);
    let tests = tests.into_iter();
    tests
        .filter_map(|(test, ms)| Some((String::from_utf8(test).ok()?, duration(Some(&ms))?)))
        .collect()
}

/// A value that is not a sensible duration counts as not recorded.
fn duration(value: Option<&[u8]>) -> Option<u32> {
    std::str::from_utf8(value?).ok()?.parse().ok()
}

fn to_json(value: &impl serde::Serialize) -> Result<String, Error> {
    serde_json::to_string(value).map_err(|e| Error::Failed(format!("cannot write the plan: {e}")))
}
