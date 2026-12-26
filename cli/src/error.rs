use std::fmt;

use redis::ErrorKind;

/// Everything that can go wrong, worded for a person reading a CI log.
#[derive(Debug)]
pub enum Error {
    /// The command line or the environment is wrong. Exit status 2.
    Usage(String),
    /// The store could not be reached, did not answer or is busy for now.
    /// `start` falls back to the static split, `check` fails. A store that
    /// refuses is `Failed`.
    Store(String),
    /// Anything else, including a check that did not pass.
    Failed(String),
}

impl Error {
    pub fn exit_status(&self) -> u8 {
        match self {
            Error::Usage(_) => 2,
            Error::Store(_) | Error::Failed(_) => 1,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match self {
            Error::Usage(message) | Error::Store(message) | Error::Failed(message) => {
                f.write_str(message)
            }
        }
    }
}

impl std::error::Error for Error {}

impl From<lexopt::Error> for Error {
    fn from(error: lexopt::Error) -> Self {
        Error::Usage(error.to_string())
    }
}

impl From<redis::RedisError> for Error {
    fn from(error: redis::RedisError) -> Self {
        if is_outage(&error) {
            return Error::Store(format!("the connection to the store failed: {error}"));
        }
        let answer = answer(error);
        if is_busy(&answer) {
            return Error::Store(format!("the store is busy for now, it answered: {answer}"));
        }
        Error::Failed(format!(
            "the store answered with an error: {answer}\n  \
             This is a mistake in the setup, not an outage: check the store's URL, password, \
             permissions and role."
        ))
    }
}

/// Whether there was no connection or no answer, as opposed to an answer that
/// is an error.
pub fn is_outage(error: &redis::RedisError) -> bool {
    // The second is a host name without an address.
    matches!(error.kind(), ErrorKind::Io | ErrorKind::InvalidClientConfig)
}

/// Whether the store said that it cannot serve anyone for now.
fn is_busy(answer: &str) -> bool {
    // A store that cannot serve EXEC puts the reason behind this.
    let wrapper = "EXECABORT Transaction discarded because of: ";
    let answer = answer.strip_prefix(wrapper).unwrap_or(answer);
    let code = answer.split(' ').next().unwrap_or_default();
    let codes = ["LOADING", "BUSY", "TRYAGAIN", "MASTERDOWN", "CLUSTERDOWN"];
    // The client library replaces the code of a refused SELECT with ERR. Of
    // these five, only BUSY is an answer to SELECT.
    codes.contains(&code) || answer.contains(" is busy running a ")
}

/// What the store said, without the client library's own wording.
fn answer(error: redis::RedisError) -> String {
    if let (Some(code), Some(detail)) = (error.code(), error.detail()) {
        return format!("{code} {detail}");
    }
    let text = error.to_string();
    // A pipeline or a transaction fails with an error for each command.
    let first = error.into_server_errors();
    match first.as_deref() {
        Some([(_, first), ..]) => format!("{} {}", first.code(), first.details().unwrap_or("")),
        _ => text,
    }
}
