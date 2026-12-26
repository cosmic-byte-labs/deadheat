//! Plans a test run for parallel CI lanes and checks that all of it was done.
//! `docs/store.md` describes the data it shares with the lanes.

mod check;
mod error;
mod files;
mod planner;
mod settings;
mod start;
mod store;
mod url;
mod wildcard;

use std::io::Write;
use std::process::ExitCode;

use error::Error;
use settings::Command;

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            say(&error.to_string());
            if let Error::Usage(_) = error {
                let _ = writeln!(std::io::stderr(), "\n{}", settings::USAGE);
            }
            ExitCode::from(error.exit_status())
        }
    }
}

fn run() -> Result<(), Error> {
    // A value that is not UTF-8 is kept, with replacement characters, so that
    // it is rejected where a name is needed rather than taken as unset.
    let env = |name: &str| std::env::var_os(name).map(|v| v.to_string_lossy().into_owned());

    match settings::parse(std::env::args_os().skip(1), env)? {
        Command::Start(settings) => start::run(&settings),
        Command::Check(settings) => check::run(&settings),
        Command::Help => print(settings::USAGE),
        Command::Version => print(concat!("deadheat ", env!("CARGO_PKG_VERSION"))),
    }
}

fn print(text: &str) -> Result<(), Error> {
    writeln!(std::io::stdout(), "{text}")
        .map_err(|e| Error::Failed(format!("cannot write to standard output: {e}")))
}

/// Tells the person reading the log something. Standard output is kept for
/// the two lines of `start`.
fn say(message: &str) {
    // Unlike eprintln!, does not panic when standard error is closed.
    let _ = writeln!(std::io::stderr(), "deadheat: {message}");
}

/// "1 batch", "2 batches".
fn count(number: usize, one: &str, many: &str) -> String {
    format!("{number} {}", if number == 1 { one } else { many })
}
