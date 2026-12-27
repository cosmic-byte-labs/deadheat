//! The command line and the environment.

use std::collections::HashMap;
use std::ffi::OsString;
use std::num::NonZeroU16;

use lexopt::prelude::*;

use crate::error::Error;

pub const USAGE: &str = "\
usage: deadheat start --lanes N --run-id ID [--attempt N] [--suite NAME]
                      [--branch NAME] [--redis-url URL]
                      [--split-tests auto|off]
                      [--files-from FILE | patterns...]
       deadheat check --mode pull|static [--run-key KEY] [--redis-url URL]
       deadheat --help | --version

A sync file is split by test over the lanes when its tests together take longer
than the lanes took in the last run, and more than 30 seconds. Set --split-tests
to off when tests of one file depend on each other or when setup_all is costly.";

const DEFAULT_PATTERN: &str = "test/**/*_test.exs";

#[derive(Debug, PartialEq)]
pub enum Command {
    Start(Start),
    Check(Check),
    Help,
    Version,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Start {
    pub suite: String,
    pub run_key: String,
    pub lanes: NonZeroU16,
    pub files: FileSource,
    /// Whether a sync file that takes longer than the lanes did is split by test.
    pub split_tests: bool,
    /// Without a store the run is static.
    pub store: Option<StoreSettings>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct StoreSettings {
    pub url: String,
    pub branch: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum FileSource {
    Patterns(Vec<String>),
    /// A file with one path per line or separated by NUL, `-` for standard input.
    List(String),
}

#[derive(Debug, PartialEq)]
pub enum Check {
    Static,
    Pull { url: String, run_key: String },
}

pub fn parse(
    args: impl IntoIterator<Item = OsString>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Command, Error> {
    let mut parser = lexopt::Parser::from_args(args);
    match parser.next()? {
        Some(Value(command)) if command == "start" => parse_start(parser, env),
        Some(Value(command)) if command == "check" => parse_check(parser, env),
        Some(Value(command)) => Err(Error::Usage(format!(
            "unknown command {command:?}, expected start or check"
        ))),
        Some(Long("help") | Short('h')) => Ok(Command::Help),
        Some(Long("version")) => Ok(Command::Version),
        Some(other) => Err(other.unexpected().into()),
        None => Err(usage("no command given, expected start or check")),
    }
}

fn parse_start(
    parser: lexopt::Parser,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Command, Error> {
    let flags = [
        "redis-url",
        "suite",
        "branch",
        "run-id",
        "attempt",
        "lanes",
        "split-tests",
        "files-from",
    ];
    let Some(given) = Given::read(parser, &flags, env)? else {
        return Ok(Command::Help);
    };

    let lanes = given
        .get("lanes", &["DEADHEAT_LANES"])
        .ok_or_else(|| usage("the number of lanes is missing: set --lanes or DEADHEAT_LANES"))?;
    let lanes = lanes.parse().map_err(|_| {
        Error::Usage(format!(
            "the number of lanes must be a whole number from 1 to {}, not {lanes:?}",
            NonZeroU16::MAX
        ))
    })?;

    let suite = given
        .get("suite", &["DEADHEAT_SUITE"])
        .unwrap_or_else(|| "default".to_string());
    let run_id = given
        .get("run-id", &["DEADHEAT_RUN_ID", "GITHUB_RUN_ID"])
        .ok_or_else(|| {
            usage("the run ID is missing: set --run-id, DEADHEAT_RUN_ID or GITHUB_RUN_ID")
        })?;
    let attempt = given
        .get("attempt", &["DEADHEAT_ATTEMPT", "GITHUB_RUN_ATTEMPT"])
        .unwrap_or_else(|| "1".to_string());
    check_name("suite", &suite)?;
    check_name("run ID", &run_id)?;
    check_name("attempt", &attempt)?;

    let split_tests = match given
        .get("split-tests", &["DEADHEAT_SPLIT_TESTS"])
        .as_deref()
    {
        None | Some("auto") => true,
        Some("off") => false,
        Some(other) => {
            return Err(Error::Usage(format!(
                "splitting files by test must be auto or off, not {other:?}"
            )));
        }
    };

    let store = match given.get("redis-url", &["DEADHEAT_REDIS_URL"]) {
        None => None,
        Some(url) => {
            let names = ["DEADHEAT_BRANCH", "GITHUB_HEAD_REF", "GITHUB_REF_NAME"];
            let branch = given.get("branch", &names).ok_or_else(|| {
                usage("the branch is missing: set --branch, DEADHEAT_BRANCH, GITHUB_HEAD_REF or GITHUB_REF_NAME")
            })?;
            Some(StoreSettings { url, branch })
        }
    };

    let files = match (given.get("files-from", &[]), given.positional) {
        (Some(_), patterns) if !patterns.is_empty() => {
            return Err(usage("give either --files-from or patterns, not both"));
        }
        (Some(list), _) => FileSource::List(list),
        (None, patterns) if patterns.is_empty() => {
            FileSource::Patterns(vec![DEFAULT_PATTERN.to_string()])
        }
        (None, patterns) => FileSource::Patterns(patterns),
    };

    Ok(Command::Start(Start {
        run_key: format!("{suite}:{run_id}:{attempt}"),
        suite,
        lanes,
        files,
        split_tests,
        store,
    }))
}

fn parse_check(
    parser: lexopt::Parser,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Command, Error> {
    let Some(given) = Given::read(parser, &["redis-url", "run-key", "mode"], env)? else {
        return Ok(Command::Help);
    };
    if let Some(value) = given.positional.first() {
        return Err(Error::Usage(format!("unexpected argument {value:?}")));
    }

    match given.get("mode", &["DEADHEAT_MODE"]).as_deref() {
        Some("static") => Ok(Command::Check(Check::Static)),
        Some("pull") => {
            let run_key = given.get("run-key", &["DEADHEAT_RUN_KEY"]).ok_or_else(|| {
                usage("the run key is missing: set --run-key or DEADHEAT_RUN_KEY")
            })?;
            check_run_key(&run_key)?;
            let url = given
                .get("redis-url", &["DEADHEAT_REDIS_URL"])
                .ok_or_else(|| {
                    usage("the store is missing: set --redis-url or DEADHEAT_REDIS_URL")
                })?;
            Ok(Command::Check(Check::Pull { url, run_key }))
        }
        Some(other) => Err(Error::Usage(format!(
            "the mode must be pull or static, not {other:?}"
        ))),
        None => Err(usage("the mode is missing: set --mode or DEADHEAT_MODE")),
    }
}

/// What the caller gave: flags and positional arguments, with the environment
/// to fall back on.
struct Given<Env> {
    flags: HashMap<String, String>,
    positional: Vec<String>,
    env: Env,
}

impl<Env: Fn(&str) -> Option<String>> Given<Env> {
    /// `None` when the caller asks for help.
    fn read(mut parser: lexopt::Parser, known: &[&str], env: Env) -> Result<Option<Self>, Error> {
        let mut flags = HashMap::new();
        let mut positional = Vec::new();
        while let Some(arg) = parser.next()? {
            match arg {
                Long(name) if known.contains(&name) => {
                    let name = name.to_string();
                    flags.insert(name, parser.value()?.string()?);
                }
                Long("help") | Short('h') => return Ok(None),
                Value(value) => positional.push(value.string()?),
                other => return Err(other.unexpected().into()),
            }
        }
        Ok(Some(Given {
            flags,
            positional,
            env,
        }))
    }

    /// The flag, else the first variable that is set, without surrounding
    /// white space: secrets are often stored with a newline. CI systems set
    /// variables that do not apply to the empty string (`GITHUB_HEAD_REF` on a
    /// push, a secret on a fork), so empty counts as not set.
    fn get(&self, flag: &str, variables: &[&str]) -> Option<String> {
        let given = self.flags.get(flag).cloned();
        given
            .into_iter()
            .chain(variables.iter().filter_map(|name| (self.env)(name)))
            .map(|value| value.trim().to_string())
            .find(|value| !value.is_empty())
    }
}

fn usage(message: &str) -> Error {
    Error::Usage(message.to_string())
}

fn is_name(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

fn check_name(what: &str, value: &str) -> Result<(), Error> {
    if is_name(value) {
        return Ok(());
    }
    Err(Error::Usage(format!(
        "the {what} may only contain letters, digits, '_', '.' and '-', not {value:?}"
    )))
}

fn check_run_key(run_key: &str) -> Result<(), Error> {
    if run_key.split(':').count() == 3 && run_key.split(':').all(is_name) {
        return Ok(());
    }
    Err(Error::Usage(format!(
        "the run key must look like <suite>:<run id>:<attempt>, as printed by deadheat start, not {run_key:?}"
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_with(args: &[&str], env: &[(&str, &str)]) -> Result<Command, Error> {
        parse(args.iter().map(OsString::from), |name| {
            let found = env.iter().find(|(key, _)| *key == name);
            found.map(|(_, value)| value.to_string())
        })
    }

    fn start(args: &[&str], env: &[(&str, &str)]) -> Start {
        match parse_with(args, env) {
            Ok(Command::Start(start)) => start,
            other => panic!("expected start settings, got {other:?}"),
        }
    }

    fn usage_error(args: &[&str], env: &[(&str, &str)]) -> String {
        match parse_with(args, env) {
            Err(Error::Usage(message)) => message,
            other => panic!("expected a usage error, got {other:?}"),
        }
    }

    #[test]
    fn start_defaults() {
        let settings = start(&["start", "--lanes", "4", "--run-id", "7"], &[]);
        assert_eq!(settings.suite, "default");
        assert_eq!(settings.run_key, "default:7:1");
        assert_eq!(settings.lanes.get(), 4);
        assert_eq!(settings.store, None);
        assert!(settings.split_tests);
        assert_eq!(
            settings.files,
            FileSource::Patterns(vec!["test/**/*_test.exs".to_string()])
        );
    }

    #[test]
    fn flags_win_over_the_environment() {
        let env = [
            ("DEADHEAT_LANES", "2"),
            ("DEADHEAT_SUITE", "env"),
            ("DEADHEAT_RUN_ID", "own"),
            ("GITHUB_RUN_ID", "github"),
            ("GITHUB_RUN_ATTEMPT", "3"),
        ];
        assert_eq!(start(&["start"], &env).run_key, "env:own:3");
        let settings = start(&["start", "--suite=flag", "--lanes=9"], &env);
        assert_eq!(settings.run_key, "flag:own:3");
        assert_eq!(settings.lanes.get(), 9);
    }

    #[test]
    fn an_empty_variable_counts_as_not_set() {
        let env = [
            ("DEADHEAT_REDIS_URL", "redis://store"),
            ("GITHUB_HEAD_REF", ""),
            ("GITHUB_REF_NAME", "main"),
        ];
        let settings = start(&["start", "--lanes", "1", "--run-id", "1"], &env);
        assert_eq!(settings.store.unwrap().branch, "main");
    }

    #[test]
    fn values_are_trimmed_and_then_empty_counts_as_not_set() {
        let env = [
            ("DEADHEAT_REDIS_URL", "redis://store\n"),
            ("DEADHEAT_BRANCH", " \t"),
            ("GITHUB_REF_NAME", "main\r\n"),
            ("DEADHEAT_SUITE", "env"),
        ];
        let args = ["start", "--lanes= 2 ", "--run-id=7\n", "--suite= "];
        let settings = start(&args, &env);
        assert_eq!(settings.run_key, "env:7:1");
        assert_eq!(settings.lanes.get(), 2);
        let store = settings.store.unwrap();
        assert_eq!((&*store.url, &*store.branch), ("redis://store", "main"));

        let env = [("DEADHEAT_REDIS_URL", " \n")];
        assert_eq!(
            start(&["start", "--lanes=1", "--run-id=1"], &env).store,
            None
        );
    }

    #[test]
    fn splitting_is_automatic_or_off() {
        let split_tests = |flag: &[&str], variable: &str| {
            let args = [&["start", "--lanes=1", "--run-id=1"], flag].concat();
            start(&args, &[("DEADHEAT_SPLIT_TESTS", variable)]).split_tests
        };
        assert!(split_tests(&[], ""));
        assert!(split_tests(&[], "auto"));
        assert!(!split_tests(&[], " off\n"));
        assert!(split_tests(&["--split-tests", "auto"], "off"));
        assert!(!split_tests(&["--split-tests=off"], "auto"));

        for value in ["0", "30", "on", "OFF", "true"] {
            let args = ["start", "--lanes=1", "--run-id=1"];
            let message = usage_error(&args, &[("DEADHEAT_SPLIT_TESTS", value)]);
            let expected = format!("must be auto or off, not {value:?}");
            assert!(message.contains(&expected), "{message}");
        }
        // The setting that this one replaced.
        let args = ["start", "--lanes=1", "--run-id=1", "--split-over=30"];
        assert!(usage_error(&args, &[]).contains("--split-over"));
    }

    #[test]
    fn help_and_version() {
        for args in [
            &["--help"][..],
            &["-h"],
            &["start", "--help"],
            &["check", "--mode=pull", "-h"],
        ] {
            assert_eq!(parse_with(args, &[]).unwrap(), Command::Help, "{args:?}");
        }
        let version = parse_with(&["--version"], &[]);
        assert_eq!(version.unwrap(), Command::Version);
        // A value is never taken for a flag.
        let branch = usage_error(&["start", "--branch", "--help"], &[]);
        assert!(branch.contains("lanes is missing"), "{branch}");
    }

    #[test]
    fn a_branch_is_required_only_with_a_store() {
        let args = ["start", "--lanes", "1", "--run-id", "1"];
        assert_eq!(start(&args, &[]).store, None);
        let message = usage_error(&args, &[("DEADHEAT_REDIS_URL", "redis://store")]);
        assert!(message.contains("branch is missing"), "{message}");
    }

    #[test]
    fn bad_start_settings_are_refused() {
        for (args, expected) in [
            (vec!["start", "--run-id", "1"], "lanes is missing"),
            (vec!["start", "--lanes", "0", "--run-id", "1"], "from 1 to"),
            (vec!["start", "--lanes", "-1", "--run-id", "1"], "from 1 to"),
            (
                vec!["start", "--lanes", "two", "--run-id", "1"],
                "from 1 to",
            ),
            (vec!["start", "--lanes", "1"], "run ID is missing"),
            (
                vec!["start", "--lanes", "1", "--run-id", "a:b"],
                "run ID may",
            ),
            (
                vec!["start", "--lanes", "1", "--run-id", "1", "--suite", "a b"],
                "suite may",
            ),
            (
                vec!["start", "--lanes", "1", "--run-id", "1", "--attempt", "é"],
                "attempt may",
            ),
            (
                vec!["start", "--lanes=1", "--run-id=1", "--files-from=-", "test"],
                "not both",
            ),
            (
                vec!["start", "--lanes=1", "--run-id=1", "--split-tests=30"],
                "must be auto or off, not \"30\"",
            ),
            (vec!["start", "--floor", "1"], "--floor"),
            (vec!["plan"], "unknown command"),
            (vec![], "no command"),
        ] {
            let message = usage_error(&args, &[]);
            assert!(message.contains(expected), "{args:?}: {message}");
        }
    }

    #[test]
    fn check_settings() {
        let static_check = parse_with(&["check"], &[("DEADHEAT_MODE", "static")]);
        assert_eq!(static_check.unwrap(), Command::Check(Check::Static));

        let args = ["check", "--mode=pull", "--run-key=a:1:2", "--redis-url=u"];
        let expected = Check::Pull {
            url: "u".to_string(),
            run_key: "a:1:2".to_string(),
        };
        assert_eq!(parse_with(&args, &[]).unwrap(), Command::Check(expected));

        for (args, expected) in [
            (vec!["check"], "mode is missing"),
            (vec!["check", "--mode", "push"], "pull or static"),
            (vec!["check", "--mode", "pull"], "run key is missing"),
            (
                vec!["check", "--mode=pull", "--run-key=a:1"],
                "must look like",
            ),
            (
                vec!["check", "--mode=pull", "--run-key=a:1:1"],
                "store is missing",
            ),
            (
                vec!["check", "--mode=static", "extra"],
                "unexpected argument",
            ),
        ] {
            let message = usage_error(&args, &[]);
            assert!(message.contains(expected), "{args:?}: {message}");
        }
    }
}
